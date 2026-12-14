defmodule Ootempl.Integration.MarkdownRenderTest do
  @moduledoc """
  End-to-end tests for Markdown insertion (`{{markdown key}}`).
  """

  use ExUnit.Case, async: false

  alias Ootempl.FixtureHelper

  @template "tmp/markdown_template.docx"
  @output "tmp/markdown_output.docx"

  setup do
    File.mkdir_p!("tmp")

    on_exit(fn ->
      File.rm(@template)
      File.rm(@output)
    end)

    :ok
  end

  defp p(text), do: ~s(<w:p><w:r><w:t xml:space="preserve">#{text}</w:t></w:r></w:p>)

  defp render(body, data, opts \\ []) do
    FixtureHelper.create_docx_with_body(@template, body)
    Ootempl.render(@template, data, @output, opts)
  end

  defp render!(body, data, opts \\ []) do
    assert :ok = render(body, data, opts)
    {:ok, xml} = OotemplTestHelpers.extract_file_for_test(@output, "word/document.xml")
    assert {:ok, _doc} = Ootempl.Xml.parse(xml)
    xml
  end

  defp markdown!(markdown, opts \\ []), do: render!(p("{{markdown md}}"), %{"md" => markdown}, markdown: opts)

  defp paragraphs(xml), do: ~r{<w:p\b(?:(?!<w:p\b).)*?</w:p>}s |> Regex.scan(xml) |> List.flatten()

  defp text(fragment) do
    ~r{<w:t[^>]*>([^<]*)</w:t>|<w:(tab|br)/>}
    |> Regex.scan(fragment)
    |> Enum.map_join(fn
      [_, text] -> unescape(text)
      [_, "", "tab"] -> "\t"
      [_, "", "br"] -> "\n"
    end)
  end

  defp unescape(text) do
    text
    |> String.replace("&lt;", "<")
    |> String.replace("&gt;", ">")
    |> String.replace("&quot;", "\"")
    |> String.replace("&amp;", "&")
  end

  defp paragraph_with(xml, needle), do: xml |> paragraphs() |> Enum.find(&(text(&1) =~ needle))

  describe "blocks" do
    test "replaces the marker paragraph with the rendered blocks, in place" do
      xml = render!(p("Before") <> p("{{markdown md}}") <> p("After"), %{"md" => "# Title\n\nBody text."})
      assert xml |> paragraphs() |> Enum.map(&text/1) == ["Before", "Title", "Body text.", "After"]
      refute xml =~ "markdown"
    end

    test "headings use the Heading styles by default" do
      xml = markdown!("# One\n\n## Two\n\n###### Six")
      assert paragraph_with(xml, "One") =~ ~s(<w:pStyle w:val="Heading1"/>)
      assert paragraph_with(xml, "Two") =~ ~s(<w:pStyle w:val="Heading2"/>)
      assert paragraph_with(xml, "Six") =~ ~s(<w:pStyle w:val="Heading6"/>)
    end

    test "heading and paragraph styles can be mapped to the template's styles" do
      xml = markdown!("# One\n\nBody", heading_1: "heading20", paragraph: "BodyText")
      assert paragraph_with(xml, "One") =~ ~s(<w:pStyle w:val="heading20"/>)
      assert paragraph_with(xml, "Body") =~ ~s(<w:pStyle w:val="BodyText"/>)
    end

    test "inline formatting" do
      xml = markdown!("Plain **bold** *italic* ~~gone~~ `code`")
      assert xml =~ ~r{<w:r><w:rPr><w:b/></w:rPr><w:t xml:space="preserve">bold</w:t></w:r>}
      assert xml =~ ~r{<w:r><w:rPr><w:i/></w:rPr><w:t xml:space="preserve">italic</w:t></w:r>}
      assert xml =~ ~r{<w:r><w:rPr><w:strike/></w:rPr><w:t xml:space="preserve">gone</w:t></w:r>}

      assert xml =~
               ~r{<w:rFonts w:ascii="Consolas" w:hAnsi="Consolas" w:cs="Consolas"/><w:shd [^>]*w:fill="F2F2F2"/></w:rPr><w:t xml:space="preserve">code</w:t>}

      assert text(paragraph_with(xml, "Plain")) == "Plain bold italic gone code"
    end

    test "escapes XML special characters exactly once" do
      xml = markdown!(~s(A & B <tag> "q" `x < y && z`))
      assert text(paragraph_with(xml, "A &")) == ~s(A & B <tag> "q" x < y && z)
      refute xml =~ "&amp;amp;"
    end

    test "soft line breaks join with a space and hard breaks become line breaks" do
      xml = markdown!("one\ntwo\\\nthree")
      assert text(paragraph_with(xml, "one")) == "one two\nthree"
    end

    test "links show their text followed by the URL" do
      xml = markdown!("See [the docs](https://example.com/docs) or <https://example.com>.")
      assert text(paragraph_with(xml, "See")) == "See the docs (https://example.com/docs) or https://example.com."
      assert xml =~ ~r{<w:color w:val="0563C1"/><w:u w:val="single"/></w:rPr><w:t xml:space="preserve">the docs</w:t>}
    end

    test "unordered lists, nested, with bullets and hanging indents" do
      xml = markdown!("- one\n- two\n  - inner\n    - deeper")

      assert text(paragraph_with(xml, "one")) == "•\tone"
      assert paragraph_with(xml, "one") =~ ~s(<w:pStyle w:val="ListParagraph"/>)
      assert paragraph_with(xml, "one") =~ ~s(<w:ind w:left="360" w:hanging="360"/>)
      assert text(paragraph_with(xml, "inner")) == "◦\tinner"
      assert paragraph_with(xml, "inner") =~ ~s(<w:ind w:left="720" w:hanging="360"/>)
      assert text(paragraph_with(xml, "deeper")) == "▪\tdeeper"
    end

    test "ordered lists number their items, honoring the start number" do
      xml = markdown!("3. three\n4. four")
      assert text(paragraph_with(xml, "three")) == "3.\tthree"
      assert text(paragraph_with(xml, "four")) == "4.\tfour"
    end

    test "loose list items keep their later paragraphs indented without a bullet" do
      xml = markdown!("1. First para.\n\n   Second para.\n\n2. Next")
      assert text(paragraph_with(xml, "First")) == "1.\tFirst para."
      second = paragraph_with(xml, "Second")
      assert text(second) == "Second para."
      assert second =~ ~s(<w:ind w:left="360"/>)
    end

    test "code blocks keep line breaks, indentation and tabs in one shaded monospaced paragraph" do
      xml = markdown!("```sh\ncurl -X POST \\\n  \"<base-url>/x\"\n\tend\n```")
      code = paragraph_with(xml, "curl")
      assert text(code) == "curl -X POST \\\n  \"<base-url>/x\"\n\tend"
      assert code =~ ~s(<w:shd w:val="clear" w:color="auto" w:fill="F2F2F2"/>)
      assert code =~ ~s(w:ascii="Consolas")
      assert xml |> paragraphs() |> length() == 1
    end

    test "code block style and font are configurable" do
      xml = markdown!("```\nx\n```", code_block: "Code", code_font: "Courier New", code_fill: nil)
      code = paragraph_with(xml, "x")
      assert code =~ ~s(<w:pStyle w:val="Code"/>)
      assert code =~ ~s(w:ascii="Courier New")
      refute code =~ "w:shd"
    end

    test "tables with a repeating bold header row, alignment and borders" do
      xml = markdown!("| Status | Meaning |\n|:-:|---|\n| 200 | **ok** |\n| 401 | denied |")

      assert [table] = ~r{<w:tbl>.*?</w:tbl>}s |> Regex.scan(xml) |> List.flatten()
      assert table =~ ~s(<w:tblW w:w="5000" w:type="pct"/>)
      assert table =~ ~s(<w:tblBorders>)
      assert length(Regex.scan(~r/<w:gridCol /, table)) == 2
      assert [header | rows] = ~r{<w:tr>.*?</w:tr>}s |> Regex.scan(table) |> List.flatten()
      assert header =~ "<w:tblHeader/>"
      assert header =~ ~r{<w:jc w:val="center"/></w:pPr><w:r><w:rPr><w:b/></w:rPr><w:t xml:space="preserve">Status</w:t>}
      assert length(rows) == 2
      assert rows |> List.last() |> text() == "401denied"
    end

    test "table style and header colors are configurable" do
      xml =
        markdown!("| A |\n|---|\n| 1 |", table: "GridTable", table_header_fill: "0B2A4A", table_header_color: "FFFFFF")

      assert xml =~ ~s(<w:tblStyle w:val="GridTable"/>)
      refute xml =~ "<w:tblBorders>"
      assert xml =~ ~s(<w:shd w:val="clear" w:color="auto" w:fill="0B2A4A"/>)
      assert xml =~ ~r{<w:b/><w:color w:val="FFFFFF"/></w:rPr><w:t xml:space="preserve">A</w:t>}
      refute xml =~ ~r{<w:color w:val="FFFFFF"/></w:rPr><w:t xml:space="preserve">1</w:t>}
    end

    test "table rows do not split across pages" do
      xml = markdown!("| A |\n|---|\n| 1 |")
      assert xml =~ "<w:trPr><w:cantSplit/><w:tblHeader/></w:trPr>"
      assert xml =~ ~r{<w:tr><w:trPr><w:cantSplit/></w:trPr><w:tc>(?:(?!</w:tr>).)*>1</w:t>}s
    end

    test "every column fits its longest word, and the rest of the width follows content length" do
      long = String.duplicate("word ", 40)
      xml = markdown!("| Status | Meaning |\n|---|---|\n| 401 | #{long}|")
      [status, meaning] = ~r/<w:gridCol w:w="(\d+)"/ |> Regex.scan(xml) |> Enum.map(fn [_, w] -> String.to_integer(w) end)
      # "Status" is 6 characters: at least 6 * 110 + 200 twips.
      assert status >= 860
      assert meaning > status * 4
      assert status + meaning <= 9360
    end

    test "inline code in a colored header row is not shaded" do
      xml = markdown!("| `error` |\n|---|\n| `x` |", table_header_color: "FFFFFF")
      assert xml =~ ~r{<w:color w:val="FFFFFF"/></w:rPr><w:t xml:space="preserve">error</w:t>}
      assert xml =~ ~r{<w:shd [^>]*/></w:rPr><w:t xml:space="preserve">x</w:t>}
    end

    test "spacing and sizes are configurable" do
      xml =
        markdown!("Body\n\n```\ncode\n```\n\n| A |\n|---|\n| 1 |\n\nAfter",
          spacing_after: 120,
          code_size: 17,
          table_size: 18
        )

      assert paragraph_with(xml, "Body") =~ ~s(<w:spacing w:after="120"/>)
      assert paragraph_with(xml, "code") =~ ~s(<w:spacing w:after="120"/>)
      assert paragraph_with(xml, "code") =~ ~s(<w:sz w:val="17"/><w:szCs w:val="17"/>)
      assert xml =~ ~r{<w:sz w:val="18"/><w:szCs w:val="18"/></w:rPr><w:t xml:space="preserve">1</w:t>}
      # The paragraph after a table keeps its distance from it.
      assert paragraph_with(xml, "After") =~ ~s(<w:spacing w:before="120" w:after="120"/>)
    end

    test "no spacing or size is set by default" do
      xml = markdown!("Body\n\n| A |\n|---|\n| 1 |\n\nAfter")
      refute xml =~ "<w:spacing"
      refute xml =~ "<w:sz "
    end

    test "block quotes and horizontal rules" do
      xml = markdown!("> quoted\n\n---\n\nafter")
      assert paragraph_with(xml, "quoted") =~ ~s(<w:ind w:left="720"/>)
      assert paragraph_with(xml, "quoted") =~ "<w:pBdr><w:left "
      assert xml =~ "<w:pBdr><w:bottom "
    end
  end

  describe "placement and data" do
    test "in a table cell, the cell still ends with a paragraph" do
      body = "<w:tbl><w:tr><w:tc>#{p("{{markdown md}}")}</w:tc></w:tr></w:tbl>"
      xml = render!(body, %{"md" => "| A |\n|---|\n| 1 |"})
      assert xml =~ ~r{</w:tbl><w:p/></w:tc>}
    end

    test "a nil value removes the paragraph" do
      xml = render!(p("Before") <> p("{{markdown md}}") <> p("After"), %{"md" => nil})
      assert xml |> paragraphs() |> Enum.map(&text/1) == ["Before", "After"]
    end

    test "the marker accepts dotted paths, any case and inner whitespace" do
      xml = render!(p("{{ Markdown  doc.Body }}"), %{doc: %{body: "Hi"}})
      assert text(paragraph_with(xml, "Hi")) == "Hi"
    end

    test "rendered Markdown is never read as placeholders" do
      xml = render!(p("{{name}}") <> p("{{markdown md}}"), %{"name" => "N", "md" => "Use `{{name}}` and {{other}}"})
      assert text(paragraph_with(xml, "Use")) == "Use {{name}} and {{other}}"
    end

    test "renders per copy inside a repeating section" do
      body = p("{{#docs}}") <> p("{{markdown body}}") <> p("{{/docs}}")
      xml = render!(body, %{"docs" => [%{"body" => "# A"}, %{"body" => "# B"}]})
      assert xml |> paragraphs() |> Enum.map(&text/1) == ["A", "B"]
    end

    test "renders in a loaded template" do
      FixtureHelper.create_docx_with_body(@template, p("{{markdown md}}"))
      {:ok, template} = Ootempl.load(@template)
      assert :ok = Ootempl.render(template, %{"md" => "# T"}, @output, markdown: [heading_1: "X"])
      {:ok, xml} = OotemplTestHelpers.extract_file_for_test(@output, "word/document.xml")
      assert xml =~ ~s(<w:pStyle w:val="X"/>)
    end
  end

  describe "errors" do
    test "a marker sharing its paragraph with other text" do
      assert {:error, {:file_processing_failed, _, {:markdown_marker_not_alone, "Guide: {{markdown md}}"}}} =
               render(p("Guide: {{markdown md}}"), %{"md" => "x"})
    end

    test "a key that is not in the data" do
      assert {:error, {:file_processing_failed, _, {:markdown_data_missing, "md", {:path_not_found, ["md"]}}}} =
               render(p("{{markdown md}}"), %{})
    end

    test "a value that is not a string" do
      assert {:error, {:file_processing_failed, _, {:markdown_not_a_string, "md"}}} =
               render(p("{{markdown md}}"), %{"md" => 1})
    end

    test "an unknown option" do
      FixtureHelper.create_docx_with_body(@template, p("x"))

      assert_raise ArgumentError, "unknown Markdown option :heading", fn ->
        Ootempl.render(@template, %{}, @output, markdown: [heading: "X"])
      end
    end
  end
end
