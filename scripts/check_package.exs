# SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

Code.require_file("reference_projects.exs", __DIR__)

defmodule AshOnetime.PackageCheck do
  @moduledoc false

  @outer_entries ["CHECKSUM", "VERSION", "contents.tar.gz", "metadata.config"]
  @forbidden_prefixes ["_build/", "config/", "deps/", "scripts/", "test/"]
  @required_entries [
    "LICENSE",
    "README.md",
    "CHANGELOG.md",
    "CONTRIBUTING.md",
    "SECURITY.md",
    "usage-rules.md",
    "documentation/reference/resource-dsl.md",
    "documentation/topics/strategies/idempotency.md",
    "documentation/topics/strategies/one-time-nonces.md",
    "documentation/topics/admission/external-effects.md",
    "documentation/topics/operations/operations.md",
    "documentation/topics/security/security-model.md",
    "documentation/dsls/DSL-AshOnetime.Resource.md",
    "documentation/dsls/DSL-AshOnetime.Install.md",
    "documentation/reference/errors.md"
  ]
  @secret_literal ~r/\b(?:api[_-]?key|password|private[_-]?key|secret)\s*[:=]\s*["'][^"']+["']/i
  @provider_crypto ~r/defmodule\s+\S*(?:Stripe|GitHub|Slack|Twilio)\S*(?:Signature|Verifier)/i
  @ex_doc_files ~w(.build .build.markdown .build.epub 404.html api-reference.html
    api-reference.md index.html llms.txt release.json search.html)
  @html_tags ~r{<!--.*?-->|<(?:script|style)\b[^>]*>.*?</(?:script|style)\s*>|<[a-z][a-z0-9:-]*(?=[\s/>])((?:[^"'<>]|"[^"]*"|'[^']*')*)>}is
  @html_attributes ~r{([^\s/="'<>]+)(?:\s*=\s*("[^"]*"|'[^']*'|[^\s"'=<>\x60]+))?}

  def run(["--docs", archive]) do
    config = Mix.Project.config()
    app = config[:app]

    {:ok, [{:application, ^app, application}]} =
      :file.consult(~c"#{Mix.Project.app_path()}/ebin/#{app}.app")

    check_docs!(archive, config[:docs].()[:extras], application[:modules], app)
    IO.puts("docs archive files and links verified")
  end

  def run(arguments), do: main(arguments)

  def check_docs!(archive, extras, modules, app) do
    entries = docs_entries!(archive)
    expected_extras = Enum.flat_map(extras, &extra_files/1)
    module_files = for module <- modules, ext <- [".html", ".md"], do: inspect(module) <> ext
    allowed = MapSet.new(@ex_doc_files ++ ["#{app}.epub" | expected_extras] ++ module_files)

    for entry <- Enum.sort(Map.keys(entries)) do
      unless MapSet.member?(allowed, entry) or
               Regex.match?(~r{\Adist/[^/]+\.(?:css|js|woff2)\z}, entry),
             do: raise("unexpected docs archive file: #{entry}")
    end

    for entry <- ["index.html" | expected_extras] do
      unless Map.has_key?(entries, entry), do: raise("missing docs archive file: #{entry}")
    end

    pages =
      for {path, html} <- entries, Path.extname(path) == ".html", into: %{} do
        {path, html_links(html)}
      end

    for {path, page} <- Enum.sort(pages), href <- page.hrefs do
      check_href!(path, href, entries, pages)
    end

    :ok
  end

  defp docs_entries!(archive) do
    case :erl_tar.extract(String.to_charlist(archive), [:compressed, :memory]) do
      {:ok, entries} ->
        Map.new(entries, fn {path, bytes} ->
          {path |> List.to_string() |> String.replace_prefix("./", ""), bytes}
        end)
        |> assert_unique_entries!(length(entries))

      {:error, reason} ->
        raise "cannot unpack docs archive #{archive}: #{inspect(reason)}"
    end
  end

  defp assert_unique_entries!(entries, count) when map_size(entries) == count, do: entries
  defp assert_unique_entries!(_entries, _count), do: raise("duplicate docs archive files")

  defp extra_files({source, options}) do
    if Keyword.has_key?(options, :url) do
      []
    else
      name = Keyword.get_lazy(options, :filename, fn -> extra_name(source) end)

      extensions =
        if Path.extname(source) == ".livemd",
          do: [".html", ".md", ".livemd"],
          else: [".html", ".md"]

      Enum.map(extensions, &(name <> &1))
    end
  end

  defp extra_files(source), do: extra_files({source, []})

  # ExDoc uses the basename slug when an extra does not set :filename.
  defp extra_name(source) do
    source
    |> Path.basename()
    |> Path.rootname()
    |> String.replace(~r/\W+/u, "-")
    |> String.trim("-")
    |> String.downcase()
  end

  defp html_links(html) do
    for [attributes] <- Regex.scan(@html_tags, html, capture: [1]),
        [name, value] <- Regex.scan(@html_attributes, attributes, capture: :all_but_first),
        reduce: %{ids: MapSet.new(), hrefs: []} do
      page ->
        case String.downcase(name) do
          "id" -> %{page | ids: MapSet.put(page.ids, attribute_value(value))}
          "href" -> %{page | hrefs: [attribute_value(value) | page.hrefs]}
          _ -> page
        end
    end
  end

  defp attribute_value(<<quote, value::binary>>) when quote in [?", ?'],
    do: decode_entities(binary_part(value, 0, byte_size(value) - 1))

  defp attribute_value(value), do: decode_entities(value)

  defp decode_entities(value) do
    Regex.replace(~r/&(?:amp|quot|apos|lt|gt|#\d+|#[xX][0-9a-fA-F]+);/, value, fn
      "&amp;" -> "&"
      "&quot;" -> "\""
      "&apos;" -> "'"
      "&lt;" -> "<"
      "&gt;" -> ">"
      <<"&#", x, code::binary>> when x in [?x, ?X] -> decode_codepoint(code, 16)
      <<"&#", code::binary>> -> decode_codepoint(code, 10)
    end)
  end

  defp decode_codepoint(code, base) do
    codepoint = code |> String.trim_trailing(";") |> String.to_integer(base)

    if codepoint in 1..0x10FFFF and codepoint not in 0xD800..0xDFFF,
      do: <<codepoint::utf8>>,
      else: "�"
  end

  defp check_href!(path, href, entries, pages) do
    uri = URI.parse(String.trim(href))
    link_path = URI.decode(uri.path || "")

    if Regex.match?(~r{(?:\A|/)blob/main(?:/|\z)}, link_path),
      do: raise("blob/main link in #{path}: #{href}")

    if is_nil(uri.scheme) and is_nil(uri.authority) do
      target = local_target(path, link_path)

      unless Map.has_key?(entries, target),
        do: raise("missing docs link target in #{path}: #{href}")

      if uri.fragment not in [nil, ""] do
        fragment = URI.decode(uri.fragment)
        ids = get_in(pages, [target, :ids]) || MapSet.new()

        unless MapSet.member?(ids, fragment),
          do: raise("missing docs link anchor in #{path}: #{href}")
      end
    end
  end

  defp local_target(path, ""), do: path

  defp local_target(path, link_path) do
    absolute =
      if String.starts_with?(link_path, "/"),
        do: link_path,
        else: "/#{Path.dirname(path)}/#{link_path}"

    target = absolute |> Path.expand() |> String.trim_leading("/")

    if target == "" or String.ends_with?(link_path, "/"),
      do: Path.join(target, "index.html"),
      else: target
  end

  def main(arguments) do
    archive = archive!(arguments)
    before_digest = digest_file(archive)
    temporary = Path.join(System.tmp_dir!(), "ash_onetime_package_#{unique()}")
    outer = Path.join(temporary, "outer")
    package = Path.join(temporary, "package")

    try do
      File.mkdir_p!(outer)
      File.mkdir_p!(package)
      assert_outer!(archive)
      extract!(archive, outer, false)
      assert_published_requirements(Path.join(outer, "metadata.config"))
      contents = Path.join(outer, "contents.tar.gz")
      entries = table!(contents, true) |> file_entries()
      expected = source_entries()

      assert_equal!(
        entries,
        expected,
        "archive entries differ from the reviewed package manifest"
      )

      extract!(contents, package, true)
      assert_bytes!(package, expected)
      inspect_entries!(package, expected)
      smoke_consumer!(package, temporary)

      after_digest = digest_file(archive)
      assert_equal!(after_digest, before_digest, "archive changed while it was being verified")

      IO.puts("package archive SHA-256: #{Base.encode16(before_digest, case: :lower)}")
      IO.puts("package entries verified: #{length(entries)} exact files")
      IO.puts("package consumer: zero-config compile and test passed")
    after
      File.rm_rf!(temporary)
    end
  end

  defp archive!([archive]), do: archive

  defp archive!(_arguments),
    do: raise("usage: check_package.exs ARCHIVE | --docs DOCS_ARCHIVE")

  defp assert_outer!(archive) do
    archive
    |> table!(false)
    |> file_entries()
    |> assert_equal!(@outer_entries, "outer Hex archive entries are inexact")
  end

  defp source_entries do
    Mix.Project.config()
    |> Keyword.fetch!(:package)
    |> Keyword.fetch!(:files)
    |> Enum.flat_map(fn path ->
      cond do
        File.regular?(path) -> [path]
        File.dir?(path) -> Path.wildcard(Path.join(path, "**/*"), match_dot: true)
        true -> raise "package input does not exist: #{path}"
      end
    end)
    |> Enum.filter(&File.regular?/1)
    |> Enum.sort()
  end

  defp assert_bytes!(package, entries) do
    for entry <- entries do
      source_digest = digest_file(entry)
      package_digest = digest_file(Path.join(package, entry))
      assert_equal!(package_digest, source_digest, "archive byte mismatch for #{entry}")
    end
  end

  defp inspect_entries!(package, entries) do
    for required <- @required_entries do
      unless required in entries, do: raise("required package entry is absent: #{required}")
    end

    for entry <- entries do
      case entry_refusal(entry) do
        nil -> :ok
        refusal -> raise refusal
      end

      source = File.read!(Path.join(package, entry))

      if String.valid?(source) do
        reject_match!(@secret_literal, source, "secret literal", entry)

        if AshOnetime.ReferenceProjects.mentioned?(source),
          do: raise("reference-project name found in #{entry}")

        reject_match!(@provider_crypto, source, "provider-specific crypto", entry)
      end
    end

    license = File.read!(Path.join(package, "LICENSE"))
    unless license =~ "MIT License", do: raise("LICENSE is not the MIT license")
  end

  def entry_refusal(entry) do
    cond do
      Enum.any?(@forbidden_prefixes, &String.starts_with?(entry, &1)) ->
        "forbidden dev/test entry in package: #{entry}"

      Enum.any?(Path.split(entry), &String.starts_with?(&1, ".")) ->
        "forbidden hidden entry in package: #{entry}"

      true ->
        nil
    end
  end

  defp smoke_consumer!(package, temporary) do
    consumer = Path.join(temporary, "consumer")
    File.mkdir_p!(Path.join(consumer, "test"))

    File.write!(
      Path.join(consumer, "mix.exs"),
      """
      defmodule PackageConsumer.MixProject do
        use Mix.Project

        def project do
          [app: :package_consumer, version: "0.1.0", elixir: "~> 1.20", deps: deps()]
        end

        def application, do: [extra_applications: [:logger]]
        defp deps, do: [{:ash_onetime, path: #{inspect(package)}}]
      end
      """
    )

    File.write!(Path.join(consumer, "test/test_helper.exs"), "ExUnit.start()\n")

    File.write!(
      Path.join(consumer, "test/zero_config_test.exs"),
      """
      defmodule PackageConsumer.ZeroConfigTest do
        use ExUnit.Case, async: true

        test "core package works with no optional dependencies or application config" do
          assert to_string(Application.spec(:ash_onetime, :vsn)) == #{inspect(Mix.Project.config()[:version])}
          assert {:ok, <<2, _::binary>>} = AshOnetime.Canonical.encode(1)
          assert :miss = AshOnetime.Cache.None.get(:crypto.strong_rand_bytes(32))
          refute Code.ensure_loaded?(AshOnetime.Plug)
          refute Code.ensure_loaded?(AshOnetime.Oban.MaintenanceWorker)
          refute function_exported?(Mix.Tasks.AshOnetime.Install, :igniter, 1)
        end
      end
      """
    )

    environment = [
      {"MIX_BUILD_PATH", Path.join(consumer, "_build")},
      {"MIX_DEPS_PATH", Path.join(consumer, "deps")},
      {"MIX_ENV", "test"}
    ]

    command!(consumer, environment, ["deps.get"])
    command!(consumer, environment, ["test"])
  end

  defp command!(directory, environment, arguments) do
    {output, status} =
      System.cmd("mix", arguments,
        cd: directory,
        env: environment,
        stderr_to_stdout: true
      )

    IO.puts(output)
    if status != 0, do: raise("consumer command failed: mix #{Enum.join(arguments, " ")}")
  end

  defp table!(archive, compressed?) do
    options = if compressed?, do: [:compressed], else: []

    case :erl_tar.table(String.to_charlist(archive), options) do
      {:ok, entries} -> Enum.map(entries, &List.to_string/1)
      {:error, reason} -> raise "cannot inspect #{archive}: #{inspect(reason)}"
    end
  end

  defp extract!(archive, directory, compressed?) do
    options = [{:cwd, String.to_charlist(directory)}]
    options = if compressed?, do: [:compressed | options], else: options

    case :erl_tar.extract(String.to_charlist(archive), options) do
      :ok -> :ok
      {:error, reason} -> raise "cannot extract #{archive}: #{inspect(reason)}"
    end
  end

  defp file_entries(entries),
    do: entries |> Enum.reject(&String.ends_with?(&1, "/")) |> Enum.sort()

  defp reject_match!(pattern, source, description, entry) do
    if Regex.match?(pattern, source), do: raise("#{description} found in #{entry}")
  end

  defp assert_equal!(value, value, _message), do: :ok
  defp assert_equal!(_actual, _expected, message), do: raise(message)

  # Published metadata must carry every consumer security floor and optional flag.
  # An exported exact Ash pin must not freeze the development override into a release.
  # Validate the archive metadata that consumers receive.
  @published_requirements %{
    ash: {">= 3.39.0 and < 4.0.0", false},
    ash_postgres: {"~> 2.15 and >= 2.15.2", false},
    ash_sql: {"~> 0.8 and >= 0.8.6", false},
    db_connection: {"~> 2.10 and >= 2.10.3", false},
    igniter: {"~> 0.8 and >= 0.8.4", true},
    mint: {"~> 1.10 and >= 1.10.2", true},
    plug: {"~> 1.20 and >= 1.20.4", true},
    postgrex: {"~> 0.22 and >= 0.22.4", false}
  }

  defp assert_published_requirements(metadata_path) do
    metadata =
      case :file.consult(metadata_path) do
        {:ok, metadata} ->
          metadata

        error ->
          raise "could not parse archive metadata #{metadata_path}: #{inspect(error)}"
      end

    {"version", shipped_version} = List.keyfind(metadata, "version", 0)

    assert_equal!(
      shipped_version,
      Mix.Project.config()[:version],
      "archive version differs from mix.exs"
    )

    {"requirements", entries} = List.keyfind(metadata, "requirements", 0)

    Enum.each(@published_requirements, fn {package, {requirement, optional}} ->
      package_name = Atom.to_string(package)

      entry = Enum.find(entries, &(List.keyfind(&1, "name", 0) == {"name", package_name}))

      unless entry do
        raise "archive metadata has no #{package} requirement entry"
      end

      {"requirement", shipped} = List.keyfind(entry, "requirement", 0)

      unless shipped == requirement do
        raise "archive #{package} requirement is #{inspect(shipped)}, not the published " <>
                "#{inspect(requirement)} — the shipped metadata drifted from mix.exs"
      end

      {"optional", shipped_optional} = List.keyfind(entry, "optional", 0)

      unless shipped_optional == optional do
        raise "archive #{package} optional flag is #{shipped_optional}, expected #{optional}"
      end
    end)
  end

  defp digest_file(path), do: path |> File.read!() |> then(&:crypto.hash(:sha256, &1))
  defp unique, do: System.unique_integer([:positive, :monotonic])
end
