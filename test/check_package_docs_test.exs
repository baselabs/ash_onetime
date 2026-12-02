# SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshOnetime.CheckPackageDocsTest do
  use ExUnit.Case, async: true

  Code.require_file("../scripts/check_package.exs", __DIR__)

  alias AshOnetime.PackageCheck

  @moduletag :tmp_dir
  @extras [
    "README.md",
    "documentation/Idempotency.md",
    {"documentation/livebooks/idempotency.livemd", filename: "idempotency-livebook"}
  ]
  @files [
    {"index.html", ~s(<a href="readme.html">Home</a>)},
    {"readme.md", ""},
    {"idempotency.html", ~s(<h2 ID='response&#45;fields'>Response fields</h2>)},
    {"idempotency.md", ""},
    {"idempotency-livebook.html", ~s(<h2 id=run>Run</h2>)},
    {"idempotency-livebook.md", ""},
    {"idempotency-livebook.livemd", ""},
    {"AshOnetime.Resource.html", ~s(<h2 id="t:schema/0">Schema</h2>)},
    {"dist/html.css", ""}
  ]

  test "resolves files, fragments and distinct guide and notebook pages", %{tmp_dir: tmp_dir} do
    html = """
    <link href=dist/html.css rel=stylesheet>
    <h2 title="markup > id='wrong'" id="here&amp;now">Here</h2>
    <a href='#here%26now'>Same page</a>
    <a href="?view=all#here&amp;now">Same page with a query</a>
    <a href="./idempotency.html?x=1&amp;y=2#response-fields">Guide</a>
    <a HREF="/idempotency-livebook.html#run">Notebook</a>
    <a href="idempotency-livebook.livemd">Source notebook</a>
    <a href="AshOnetime.Resource.html#t%3Aschema%2F0">Module</a>
    <a href="#">Top</a>
    <a href="https://example.invalid/elsewhere#remote">External</a>
    <a href="//example.invalid/elsewhere#remote">External</a>
    <!-- <a href="missing.html">Comment</a> -->
    <script>const template = '<a href="missing.html">Script</a>';</script>
    """

    assert :ok = check(tmp_dir, html)
  end

  test "rejects undeclared pages and notebook downloads", %{tmp_dir: tmp_dir} do
    for name <- ["idempotency-1.html", "idempotency-1.md", "idempotency.livemd"] do
      assert_raise RuntimeError, "unexpected docs archive file: #{name}", fn ->
        check(tmp_dir, "", [{name, ""} | @files])
      end
    end
  end

  test "requires each declared extra's generated files", %{tmp_dir: tmp_dir} do
    files = List.keydelete(@files, "idempotency-livebook.html", 0)

    assert_raise RuntimeError, "missing docs archive file: idempotency-livebook.html", fn ->
      check(tmp_dir, "", files)
    end
  end

  test "rejects broken file and anchor links", %{tmp_dir: tmp_dir} do
    assert_raise RuntimeError, "missing docs link target in readme.html: missing.html#run", fn ->
      check(tmp_dir, ~s(<a href="missing.html#run">Missing file</a>))
    end

    assert_raise RuntimeError,
                 "missing docs link anchor in readme.html: idempotency.html#run",
                 fn ->
                   check(
                     tmp_dir,
                     ~s(<a href="idempotency.html#run">Anchor on a different page</a>)
                   )
                 end

    assert_raise RuntimeError, "missing docs link anchor in readme.html: #fake", fn ->
      check(tmp_dir, ~s(<h2 data-id="fake" title="id='fake'">Fake</h2><a href="#fake">Fake</a>))
    end
  end

  test "rejects mutable source links and accepts pinned source links", %{tmp_dir: tmp_dir} do
    href = "https://github.com/example/project/blob/main/README.md#L1"

    assert_raise RuntimeError, "blob/main link in readme.html: #{href}", fn ->
      check(tmp_dir, ~s(<a href="#{href}">Source</a>))
    end

    pinned = String.replace(href, "/blob/main/", "/blob/v1.0.0/")
    assert :ok = check(tmp_dir, ~s(<a href="#{pinned}">Source</a>))
  end

  defp check(tmp_dir, html, files \\ @files) do
    archive = Path.join(tmp_dir, "docs.tar.gz")
    entries = for {path, content} <- [{"readme.html", html} | files], do: {~c"#{path}", content}
    assert :ok = :erl_tar.create(~c"#{archive}", entries, [:compressed])
    PackageCheck.check_docs!(archive, @extras, [AshOnetime.Resource], :ash_onetime)
  end
end
