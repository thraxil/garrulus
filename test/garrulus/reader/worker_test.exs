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

  @old_modified "Fri, 01 Jan 2027 10:00:00 GMT"
  @new_modified "Sat, 02 Jan 2027 11:00:00 GMT"
  @default_headers [{"ETag", "\"new etag\""}, {"Last-Modified", @new_modified}]

  # serves a single canned response on a random local port
  # and sends the request it received to the test process
  defp serve(status_line, body, headers) do
    test_pid = self()

    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

    {:ok, port} = :inet.port(listener)

    start_supervised!(
      {Task,
       fn ->
         {:ok, socket} = :gen_tcp.accept(listener)
         {:ok, request} = :gen_tcp.recv(socket, 0)
         send(test_pid, {:request, request})

         :gen_tcp.send(socket, [
           "HTTP/1.1 #{status_line}\r\n",
           Enum.map(headers, fn {k, v} -> "#{k}: #{v}\r\n" end),
           "Content-Length: #{byte_size(body)}\r\n",
           "Connection: close\r\n\r\n",
           body
         ])

         :gen_tcp.close(socket)
       end}
    )

    "http://127.0.0.1:#{port}/feed"
  end

  defp fetch(status_line, body, opts \\ []) do
    url = serve(status_line, body, Keyword.get(opts, :headers, @default_headers))

    feed =
      %{url: url, backoff: 2, etag: "\"old etag\"", last_modified: @old_modified}
      |> Map.merge(Keyword.get(opts, :feed, %{}))
      |> feed_fixture()

    capture_io(fn -> Worker.run(feed, 0) end)
    [log] = Reader.list_fetchlogs()
    {Reader.get_feed!(feed.id), log}
  end

  defp request_headers() do
    assert_received {:request, request}
    [_request_line | lines] = String.split(request, "\r\n", trim: true)

    Map.new(lines, fn line ->
      [k, v] = String.split(line, ": ", parts: 2)
      {String.downcase(k), v}
    end)
  end

  defp minutes_ago(minutes) do
    NaiveDateTime.utc_now(:second) |> NaiveDateTime.add(-minutes, :minute)
  end

  test "skips a feed fetched less than 30 minutes ago" do
    last_fetched = minutes_ago(29)
    {feed, log} = fetch("200 OK", @rss, feed: %{last_fetched: last_fetched})

    refute_received {:request, _}
    assert %{status: :skipped, new_entries: 0} = log

    # due again once the 30 minutes are up, but otherwise unchanged
    assert feed.next_fetch == NaiveDateTime.add(last_fetched, 30, :minute)
    assert feed.last_fetched == last_fetched
    assert feed.last_failed == ~N[2023-02-20 12:03:00]
    assert feed.backoff == 2
  end

  test "fetches a feed last fetched more than 30 minutes ago" do
    {_feed, log} = fetch("200 OK", @rss, feed: %{last_fetched: minutes_ago(31)})

    assert_received {:request, _}
    assert log.status == :ok
  end

  test "sends the stored validators back unchanged" do
    fetch("304 Not Modified", "", feed: %{etag: "W/\"weak\""})
    headers = request_headers()

    assert headers["if-none-match"] == "W/\"weak\""
    assert headers["if-modified-since"] == @old_modified
    refute Map.has_key?(headers, "etag")
  end

  test "makes an unconditional request when there are no validators" do
    fetch("200 OK", @rss, feed: %{etag: nil, last_modified: nil})
    headers = request_headers()

    refute Map.has_key?(headers, "if-none-match")
    refute Map.has_key?(headers, "if-modified-since")
  end

  test "response header names are case-insensitive" do
    {feed, _log} =
      fetch("200 OK", @rss, headers: [{"etag", "\"abc\""}, {"LAST-MODIFIED", @new_modified}])

    assert feed.etag == "\"abc\""
    assert feed.last_modified == @new_modified
  end

  test "validators missing from the response are cleared" do
    {feed, log} = fetch("200 OK", @rss, headers: [])

    assert feed.etag == nil
    assert feed.last_modified == nil
    assert feed.backoff == 0
    assert log.status == :ok
  end

  test "an etag too long to store is ignored" do
    {feed, log} = fetch("200 OK", @rss, headers: [{"ETag", String.duplicate("a", 256)}])

    assert feed.etag == nil
    assert log.status == :ok
  end

  test "200 parses the feed and stores the validators" do
    {feed, log} = fetch("200 OK", @rss)

    assert [%{title: "First Post"}] = Reader.list_entries()
    assert feed.etag == "\"new etag\""
    assert feed.last_modified == @new_modified
    assert feed.backoff == 0
    assert %{status: :ok, response_status_code: 200, new_entries: 1} = log
  end

  test "200 with an unparseable body is a failure" do
    {feed, log} = fetch("200 OK", "not a feed")

    # storing the new validators would turn the next fetch into a 304
    assert feed.etag == "\"old etag\""
    assert feed.last_modified == @old_modified
    assert feed.backoff == 3
    assert %{status: :failed, response_status_code: 200} = log
  end

  test "304 is a success with no new entries" do
    {feed, log} = fetch("304 Not Modified", "")

    assert feed.etag == "\"old etag\""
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
      assert feed.etag == "\"old etag\""
      assert feed.backoff == 3
      assert %{status: :failed, response_status_code: unquote(code), new_entries: 0} = log

      # hackney discards the bodies of redirects
      expected_body = if unquote(code) == 301, do: "", else: @rss
      assert log.response_body == expected_body
    end
  end
end
