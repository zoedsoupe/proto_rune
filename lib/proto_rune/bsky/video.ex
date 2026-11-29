defmodule ProtoRune.Bsky.Video do
  @moduledoc """
  Video endpoints of the Bluesky lexicon (`app.bsky.video.*`).

  Videos are processed by a dedicated service, `service_url/0`
  (`https://video.bsky.app`), not by the PDS. `upload_video/4` posts
  the raw mp4 there and returns the processing `jobStatus`; poll
  `get_job_status/3` with `base_url: ProtoRune.Bsky.Video.service_url()`
  until the state is `"JOB_STATE_COMPLETED"` and the response carries
  the processed `blob` to embed. `get_upload_limits/2`, in contrast, is
  implemented by the PDS and needs no `:base_url`.

  A simpler alternative is `ProtoRune.Bsky.post/3` with the `:video`
  option: it uploads the mp4 to the PDS as a regular blob and embeds
  it, and the video service picks it up for processing after the post
  is created. `upload_video/4` is the recommended flow when the post
  should only go out once the video is processed.

  The video service authenticates with the session's regular
  credentials (`ProtoRune.Session.authorization_headers/3`): a `Bearer`
  access token for app-password sessions, a DPoP proof for OAuth
  sessions. The official clients mint a dedicated service-auth token
  with `com.atproto.server.getServiceAuth` instead; that endpoint is
  not implemented here.

  Responses from these functions are plain string-keyed JSON maps.
  """

  alias ProtoRune.Client
  alias ProtoRune.Session
  alias ProtoRune.XRPC

  @video_service "https://video.bsky.app"
  @type target :: Client.t() | Session.t()

  @doc """
  The base URL of the Bluesky video service.
  """
  @spec service_url() :: String.t()
  def service_url, do: @video_service

  @doc """
  Get status details for a video processing job.

  Served by the video service, so pass its base URL in opts:

      {:ok, %{"jobStatus" => status}} =
        Video.get_job_status(session, %{job_id: job_id},
          base_url: ProtoRune.Bsky.Video.service_url()
        )

  https://docs.bsky.app/docs/api/app-bsky-video-get-job-status
  """
  @spec get_job_status(target(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def get_job_status(target, params, opts \\ []) when is_map(params) do
    job_id = Map.get(params, :job_id, Map.get(params, "jobId"))

    XRPC.get(
      target,
      "app.bsky.video.getJobStatus",
      Keyword.put(opts, :params, %{"jobId" => job_id})
    )
  end

  @doc """
  Get video upload limits for the authenticated user.

  Implemented by the PDS, so no `:base_url` option is needed.

  https://docs.bsky.app/docs/api/app-bsky-video-get-upload-limits
  """
  @spec get_upload_limits(target(), keyword()) :: {:ok, map()} | {:error, term()}
  def get_upload_limits(target, opts \\ []) do
    XRPC.get(target, "app.bsky.video.getUploadLimits", opts)
  end

  @doc """
  Uploads a video to the Bluesky video service for processing.

  `data` is the raw mp4 bytes and `content_type` its MIME type
  (`"video/mp4"`). The optional `:name` option sets the upload filename
  (default: `"video.mp4"`). Returns a string-keyed map containing
  `"jobStatus"`; poll
  `get_job_status/3` (with `base_url: service_url()`) until
  `status["state"]` is `"JOB_STATE_COMPLETED"` and `status["blob"]` holds the
  processed blob reference, ready for `ProtoRune.Bsky.Embed.video/2`.

  ## Options

    * `:http` - options forwarded to `ProtoRune.HTTPClient.request/3`.
    * `:name` - upload filename (default: `"video.mp4"`).

  https://docs.bsky.app/docs/api/app-bsky-video-upload-video

  ## Examples

      {:ok, %{"jobStatus" => %{"jobId" => job_id}}} =
        Video.upload_video(session, mp4_data, "video/mp4")
  """
  @spec upload_video(target(), binary(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def upload_video(target, data, content_type \\ "video/mp4", opts \\ [])
      when is_binary(data) and is_binary(content_type) do
    XRPC.post(target, "app.bsky.video.uploadVideo",
      params: %{
        "did" => actor_did(target),
        "name" => Keyword.get(opts, :name, "video.mp4")
      },
      body: data,
      content_type: content_type,
      base_url: @video_service,
      http: Keyword.get(opts, :http, [])
    )
  end

  defp actor_did(%Client{session: session}), do: Session.did(session)
  defp actor_did(session), do: Session.did(session)
end
