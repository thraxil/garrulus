defmodule Garrulus.Reader.WorkerTest do
  use Garrulus.DataCase

  import ExUnit.CaptureIO
  import Garrulus.ReaderFixtures

  alias Garrulus.Reader
  alias Garrulus.Reader.Worker

  @rss """
  <?xml version="1.0" encoding="UTF-8"?>
  <rss version="2.0">
    <channel>
      <title>Test Feed</title>
      <link>http://example.com/</link>
      <description>a feed</description>
      <item>
        <title>First Post</title>
        <link>http://example.com/1</link>
        <guid>http://example.com/1</guid>
        <description>hello</description>
      </item>
    </channel>
  </rss>
  """

  # serves a single canned response on a random local port
  defp serve(status_line, body) do
    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

    {:ok, port} = :inet.port(listener)

    start_supervised!(
      {Task,
       fn ->
         {:ok, socket} = :gen_tcp.accept(listener)
         {:ok, _request} = :gen_tcp.recv(socket, 0)

         :gen_tcp.send(socket, [
           "HTTP/1.1 #{status_line}\r\n",
           "ETag: \"new etag\"\r\n",
           "Content-Length: #{byte_size(body)}\r\n",
           "Connection: close\r\n\r\n",
           body
         ])

         :gen_tcp.close(socket)
       end}
    )

    "http://127.0.0.1:#{port}/feed"
  end

  defp fetch(status_line, body) do
    feed = feed_fixture(%{url: serve(status_line, body), backoff: 2, etag: "old etag"})
    capture_io(fn -> Worker.fetch_and_process({:ok, feed, %{}}) end)
    [log] = Reader.list_fetchlogs()
    {Reader.get_feed!(feed.id), log}
  end

  test "200 parses the feed and stores the etag" do
    {feed, log} = fetch("200 OK", @rss)

    assert [%{title: "First Post"}] = Reader.list_entries()
    assert feed.etag == "\"new etag\""
    assert feed.backoff == 0
    assert %{status: :ok, response_status_code: 200, new_entries: 1} = log
  end

  test "200 with an unparseable body is a failure" do
    {feed, log} = fetch("200 OK", "not a feed")

    assert feed.backoff == 3
    assert %{status: :failed, response_status_code: 200} = log
  end

  test "304 is a success with no new entries" do
    {feed, log} = fetch("304 Not Modified", "")

    assert feed.etag == "old etag"
    assert feed.backoff == 0
    assert %{status: :ok, response_status_code: 304, new_entries: 0} = log
  end

  for {code, status_line} <- [
        {301, "301 Moved Permanently"},
        {404, "404 Not Found"},
        {410, "410 Gone"},
        {500, "500 Internal Server Error"}
      ] do
    test "#{code} is a failure and the body is not parsed" do
      # a valid feed in the body makes sure that we really don't parse it
      {feed, log} = fetch(unquote(status_line), @rss)

      assert Reader.list_entries() == []
      assert feed.etag == "old etag"
      assert feed.backoff == 3
      assert %{status: :failed, response_status_code: unquote(code), new_entries: 0} = log

      # hackney discards the bodies of redirects
      expected_body = if unquote(code) == 301, do: "", else: @rss
      assert log.response_body == expected_body
    end
  end
end
