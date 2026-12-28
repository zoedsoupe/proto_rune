defmodule ProtoRune.SessionManagerTest do
  use ProtoRune.TestCase, async: true

  alias ProtoRune.Atproto.OAuth.Client
  alias ProtoRune.Atproto.OAuth.Session, as: OAuthSession
  alias ProtoRune.Atproto.Session, as: AppPasswordSession
  alias ProtoRune.SessionManager

  @issuer "https://auth.test"
  @token_url "https://auth.test/oauth/token"
  @did "did:plc:test123"
  @exp 4_000_000_000

  defmodule MemoryStore do
    @moduledoc false
    @behaviour ProtoRune.Session.Store

    def start_link do
      Agent.start_link(fn -> %{sessions: %{}, events: []} end)
    end

    @impl true
    def get(did, opts) do
      Agent.get_and_update(opts[:pid], fn state ->
        result = Map.fetch(state.sessions, did)
        reply = if result == :error, do: :not_found, else: result
        {reply, %{state | events: [{:get, did} | state.events]}}
      end)
    end

    @impl true
    def put(did, session, opts) do
      Agent.update(opts[:pid], fn state ->
        %{
          state
          | sessions: Map.put(state.sessions, did, session),
            events: [{:put, did} | state.events]
        }
      end)
    end

    @impl true
    def delete(did, opts) do
      Agent.update(opts[:pid], fn state ->
        %{
          state
          | sessions: Map.delete(state.sessions, did),
            events: [{:delete, did} | state.events]
        }
      end)
    end

    def events(pid), do: Agent.get(pid, &Enum.reverse(&1.events))
    def fetch(pid, did), do: Agent.get(pid, &Map.fetch(&1.sessions, did))
  end

  setup do
    {:ok, store_pid} = MemoryStore.start_link()
    on_exit(fn -> if Process.alive?(store_pid), do: Agent.stop(store_pid) end)
    {:ok, store: {MemoryStore, [pid: store_pid]}, store_pid: store_pid}
  end

  describe "child specification and option validation" do
    test "uses a transient restart policy" do
      assert %{restart: :transient} = SessionManager.child_spec(session: app_password_session())
    end

    test "returns an error when the required session is missing" do
      assert {:error, :missing_session} = SessionManager.start_link([])
    end

    test "returns an error for invalid option values without raising" do
      session = app_password_session()

      assert {:error, {:invalid_option, :refresh_fraction, 2}} =
               SessionManager.start_link(session: session, refresh_fraction: 2)

      assert {:error, {:invalid_option, :unknown, true}} =
               SessionManager.start_link(session: session, unknown: true)

      assert {:error, {:invalid_option, :session, :invalid}} =
               SessionManager.start_link(session: :invalid)
    end
  end

  describe "session refresh" do
    test "runs refresh asynchronously, serves the current session, and deduplicates callers" do
      test_pid = self()

      http =
        fake_http(fn :post, _url, _opts ->
          send(test_pid, {:refresh_started, self()})

          receive do
            :continue_refresh -> refresh_response()
          end
        end)

      {:ok, pid} =
        start_manager(
          session: app_password_session(),
          refresh_opts: [http: http],
          refresh_fraction: 1.0
        )

      first = Task.async(fn -> SessionManager.refresh(pid) end)
      assert_receive {:refresh_started, refresh_pid}, 1_000

      assert %AppPasswordSession{refresh_jwt: "rt-1"} = SessionManager.get_session(pid)

      second = Task.async(fn -> SessionManager.refresh(pid) end)

      assert_eventually(fn -> length(:sys.get_state(pid).refresh_waiters) == 2 end)
      refute_receive {:refresh_started, _other_pid}, 50

      send(refresh_pid, :continue_refresh)

      assert {:ok, %AppPasswordSession{refresh_jwt: "rt-2"}} = Task.await(first)
      assert {:ok, %AppPasswordSession{refresh_jwt: "rt-2"}} = Task.await(second)
      assert %AppPasswordSession{refresh_jwt: "rt-2"} = SessionManager.get_session(pid)
      refute_receive {:refresh_started, _other_pid}, 50
    end

    test "invokes on_update and stores the fresh session after a successful refresh", %{
      store: store,
      store_pid: store_pid
    } do
      test_pid = self()
      http = fake_http(fn :post, _url, _opts -> refresh_response() end)

      {:ok, pid} =
        start_manager(
          session: app_password_session(),
          refresh_opts: [http: http],
          store: store,
          on_update: fn session -> send(test_pid, {:updated, session}) end,
          refresh_fraction: 1.0
        )

      assert {:ok, %AppPasswordSession{refresh_jwt: "rt-2"} = fresh} = SessionManager.refresh(pid)
      assert_receive {:updated, ^fresh}
      assert {:ok, ^fresh} = MemoryStore.fetch(store_pid, @did)
      assert {:put, @did} in MemoryStore.events(store_pid)
    end

    test "loads the newer stored session on boot", %{store: store, store_pid: store_pid} do
      stored = app_password_session(refresh_jwt: "stored-refresh", expires_at: @exp)
      boot = app_password_session(refresh_jwt: "boot-refresh", expires_at: @exp - 60)
      :ok = MemoryStore.put(@did, stored, elem(store, 1))

      {:ok, pid} = start_manager(session: boot, store: store, refresh_fraction: 1.0)

      assert %AppPasswordSession{refresh_jwt: "stored-refresh"} = SessionManager.get_session(pid)
      assert {:get, @did} in MemoryStore.events(store_pid)
    end
  end

  describe "logout" do
    test "revokes app-password credentials, deletes the stored session, and invokes on_delete", %{
      store: store,
      store_pid: store_pid
    } do
      test_pid = self()

      http =
        fake_http(fn :post, url, _opts ->
          send(test_pid, {:revoked, url})
          {:ok, %{status: 200, body: "", headers: []}}
        end)

      {:ok, pid} =
        start_manager(
          session: app_password_session(),
          refresh_opts: [http: http],
          store: store,
          on_delete: fn did -> send(test_pid, {:deleted, did}) end,
          refresh_fraction: 1.0
        )

      ref = Process.monitor(pid)
      assert :ok = SessionManager.logout(pid)

      assert_receive {:revoked, "https://pds.test/xrpc/com.atproto.server.deleteSession"}
      assert_receive {:deleted, @did}
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}
      assert :error = MemoryStore.fetch(store_pid, @did)
      assert {:delete, @did} in MemoryStore.events(store_pid)
    end

    test "stops normally without restarting under a supervisor" do
      test_pid = self()

      http =
        fake_http(fn :post, _url, _opts ->
          send(test_pid, :logout_revoke)
          {:ok, %{status: 200, body: "", headers: []}}
        end)

      supervisor =
        start_supervised!(%{
          id: :logout_test_supervisor,
          start:
            {Supervisor, :start_link,
             [
               [
                 {SessionManager,
                  session: app_password_session(),
                  refresh_opts: [http: http],
                  refresh_fraction: 1.0}
               ],
               [strategy: :one_for_one]
             ]},
          type: :supervisor
        })

      [{SessionManager, pid, :worker, _}] = Supervisor.which_children(supervisor)

      assert :ok = SessionManager.logout(pid)
      assert_receive :logout_revoke
      assert_eventually(fn -> child_stopped?(supervisor) end)
      refute_receive :logout_revoke, 50
    end
  end

  describe "invalid_grant" do
    test "deletes the stored session, invokes on_delete, and is not restarted under a supervisor",
         %{
           store: store,
           store_pid: store_pid
         } do
      test_pid = self()
      client = oauth_client()
      session = oauth_session(client)

      http =
        fake_http(fn :post, @token_url, _opts ->
          send(test_pid, :invalid_grant_request)

          {:ok,
           %{
             status: 400,
             body: %{"error" => "invalid_grant", "error_description" => "Refresh token expired"},
             headers: []
           }}
        end)

      :ok = MemoryStore.put(@did, session, elem(store, 1))

      supervisor =
        start_supervised!(%{
          id: :invalid_grant_test_supervisor,
          start:
            {Supervisor, :start_link,
             [
               [
                 {SessionManager,
                  session: session,
                  refresh_opts: [client: client, http: http],
                  store: store,
                  on_delete: fn did -> send(test_pid, {:deleted, did}) end,
                  refresh_fraction: 0.0}
               ],
               [strategy: :one_for_one]
             ]},
          type: :supervisor
        })

      assert_receive :invalid_grant_request, 1_000
      assert_receive {:deleted, @did}, 1_000
      assert_eventually(fn -> child_stopped?(supervisor) end)
      assert :error = MemoryStore.fetch(store_pid, @did)
      assert {:delete, @did} in MemoryStore.events(store_pid)
      refute_receive :invalid_grant_request, 100
    end
  end

  describe "ProtoRune supervisor integration" do
    test "uses the instance Task.Supervisor when available" do
      instance = Module.concat(__MODULE__, "Instance#{System.unique_integer([:positive])}")
      start_supervised!({ProtoRune, name: instance})

      task_supervisor = ProtoRune.Supervisor.task_supervisor_name(instance)
      assert Process.whereis(task_supervisor)

      test_pid = self()

      http =
        fake_http(fn :post, _url, _opts ->
          send(test_pid, {:instance_refresh_started, self()})

          receive do
            :continue_refresh -> refresh_response()
          end
        end)

      {:ok, pid} =
        start_manager(
          session: app_password_session(),
          refresh_opts: [http: http],
          instance: instance,
          refresh_fraction: 1.0
        )

      refresh = Task.async(fn -> SessionManager.refresh(pid) end)
      assert_receive {:instance_refresh_started, task_pid}, 1_000
      assert task_pid in Task.Supervisor.children(task_supervisor)
      send(task_pid, :continue_refresh)

      assert {:ok, %AppPasswordSession{refresh_jwt: "rt-2"}} = Task.await(refresh)
    end
  end

  defp start_manager(opts) do
    {:ok, pid} = SessionManager.start_link(opts)
    Process.unlink(pid)
    on_exit(fn -> if Process.alive?(pid), do: GenServer.stop(pid, :normal) end)
    {:ok, pid}
  end

  defp child_stopped?(supervisor) do
    case Enum.find(Supervisor.which_children(supervisor), fn {id, _pid, _type, _modules} ->
           id == SessionManager
         end) do
      {_id, :undefined, _type, _modules} -> true
      _other -> false
    end
  end

  defp assert_eventually(fun, attempts \\ 40) do
    if fun.() do
      :ok
    else
      if attempts == 0 do
        flunk("condition not met in time")
      else
        Process.sleep(10)
        assert_eventually(fun, attempts - 1)
      end
    end
  end

  defp app_password_session(opts \\ []) do
    %AppPasswordSession{
      access_jwt: jwt(@exp),
      refresh_jwt: Keyword.get(opts, :refresh_jwt, "rt-1"),
      did: @did,
      handle: "alice.test",
      service_url: Keyword.get(opts, :service_url, "https://pds.test/xrpc"),
      expires_at: Keyword.get(opts, :expires_at, @exp)
    }
  end

  defp refresh_response do
    {:ok,
     %{
       status: 200,
       body:
         JSON.encode!(%{
           "accessJwt" => jwt(@exp),
           "refreshJwt" => "rt-2",
           "did" => @did,
           "handle" => "alice.test"
         }),
       headers: []
     }}
  end

  defp jwt(exp) do
    header = Base.url_encode64(JSON.encode!(%{"alg" => "ES256"}), padding: false)
    payload = Base.url_encode64(JSON.encode!(%{"exp" => exp}), padding: false)
    "#{header}.#{payload}.sig"
  end

  defp oauth_client do
    {:ok, client} =
      Client.new(
        client_id: "https://myapp.test/oauth/client-metadata.json",
        redirect_uri: "https://myapp.test/oauth/callback"
      )

    client
  end

  defp oauth_session(client) do
    %OAuthSession{
      did: @did,
      handle: "alice.test",
      access_token: "at-1",
      refresh_token: "rt-1",
      token_type: "DPoP",
      service_url: "https://pds.test",
      issuer: @issuer,
      token_endpoint: @token_url,
      dpop_key: client.dpop_key,
      dpop_jwk: client.dpop_jwk,
      expires_at: @exp
    }
  end
end
