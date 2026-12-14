defmodule Ootempl.Integration.SectionRenderTest do
  @moduledoc """
  End-to-end tests for repeating sections (`{{#list}}` ... `{{/list}}` around
  body content).
  """

  use ExUnit.Case, async: false

  alias Ootempl.FixtureHelper

  @template "tmp/section_template.docx"
  @output "tmp/section_output.docx"

  setup do
    File.mkdir_p!("tmp")

    on_exit(fn ->
      File.rm(@template)
      File.rm(@output)
    end)

    :ok
  end

  defp p(text), do: ~s(<w:p><w:r><w:t xml:space="preserve">#{text}</w:t></w:r></w:p>)

  defp render(body, data) do
    FixtureHelper.create_docx_with_body(@template, body)
    Ootempl.render(@template, data, @output)
  end

  defp render!(body, data) do
    assert :ok = render(body, data)
    {:ok, xml} = OotemplTestHelpers.extract_file_for_test(@output, "word/document.xml")
    xml
  end

  # Paragraph texts of the rendered body, in order.
  defp texts(xml) do
    ~r{<w:p\b.*?</w:p>}s
    |> Regex.scan(xml)
    |> List.flatten()
    |> Enum.map(fn paragraph ->
      ~r{<w:t[^>]*>([^<]*)</w:t>} |> Regex.scan(paragraph) |> Enum.map_join(&Enum.at(&1, 1))
    end)
  end

  describe "repeating body content" do
    test "repeats the paragraphs between the markers once per item, in order" do
      body = p("Before") <> p("{{#items}}") <> p("Item {{name}}") <> p("Note {{note}}") <> p("{{/items}}") <> p("After")

      xml =
        render!(body, %{
          "items" => [%{"name" => "A", "note" => "first"}, %{"name" => "B", "note" => "second"}]
        })

      assert texts(xml) == ["Before", "Item A", "Note first", "Item B", "Note second", "After"]
    end

    test "copies read enclosing fields as well as the item's" do
      body = p("{{#items}}") <> p("{{client}}: {{name}}") <> p("{{/items}}")
      xml = render!(body, %{"client" => "P32H", "items" => [%{"name" => "A"}, %{"name" => "B"}]})
      assert texts(xml) == ["P32H: A", "P32H: B"]
    end

    test "an item field hides an enclosing field of the same name, whatever its case or key type" do
      body = p("{{#items}}") <> p("{{name}}") <> p("{{/items}}") <> p("{{name}}")
      xml = render!(body, %{name: "top", items: [%{"Name" => "inner"}]})
      assert texts(xml) == ["inner", "top"]
    end

    test "repeats tables, including tables whose rows repeat over an item's list" do
      table = """
      <w:tbl>
        <w:tr><w:tc>#{p("Desc")}</w:tc><w:tc>#{p("Amount")}</w:tc></w:tr>
        <w:tr><w:tc>#{p("{{lines.desc}}")}</w:tc><w:tc>#{p("{{lines.amount}}")}</w:tc></w:tr>
      </w:tbl>
      """

      body = p("{{#claims}}") <> p("Claim {{number}}") <> table <> p("{{/claims}}")

      xml =
        render!(body, %{
          "claims" => [
            %{"number" => "1", "lines" => [%{"desc" => "x", "amount" => "10"}, %{"desc" => "y", "amount" => "20"}]},
            %{"number" => "2", "lines" => [%{"desc" => "z", "amount" => "30"}]}
          ]
        })

      assert texts(xml) == [
               "Claim 1",
               "Desc",
               "Amount",
               "x",
               "10",
               "y",
               "20",
               "Claim 2",
               "Desc",
               "Amount",
               "z",
               "30"
             ]

      assert length(Regex.scan(~r/<w:tbl>/, xml)) == 2
    end

    test "nests sections" do
      body =
        p("{{#groups}}") <>
          p("Group {{title}}") <> p("{{#fields}}") <> p("{{title}}.{{name}}") <> p("{{/fields}}") <> p("{{/groups}}")

      xml =
        render!(body, %{
          "groups" => [
            %{"title" => "g1", "fields" => [%{"name" => "a"}, %{"name" => "b"}]},
            %{"title" => "g2", "fields" => [%{"name" => "c"}]}
          ]
        })

      assert texts(xml) == ["Group g1", "g1.a", "g1.b", "Group g2", "g2.c"]
    end

    test "reads the list from a dotted path" do
      body = p("{{#report.rows}}") <> p("{{value}}") <> p("{{/report.rows}}")
      xml = render!(body, %{report: %{rows: [%{value: 1}, %{value: 2}]}})
      assert texts(xml) == ["1", "2"]
    end

    test "an empty or nil list removes the section and its markers" do
      body = p("Before") <> p("{{#items}}") <> p("{{name}}") <> p("{{/items}}") <> p("After")

      assert texts(render!(body, %{"items" => []})) == ["Before", "After"]
      assert texts(render!(body, %{"items" => nil})) == ["Before", "After"]
    end

    test "conditionals inside a copy use the item's data" do
      body = p("{{#items}}") <> p("{{if flagged}}") <> p("{{name}} is flagged") <> p("{{endif}}") <> p("{{/items}}")

      xml =
        render!(body, %{"items" => [%{"name" => "A", "flagged" => true}, %{"name" => "B", "flagged" => false}]})

      assert texts(xml) == ["A is flagged"]
    end

    test "a section hidden by a conditional is never rendered, so its list need not exist" do
      body = p("{{if show}}") <> p("{{#missing}}") <> p("{{name}}") <> p("{{/missing}}") <> p("{{endif}}") <> p("End")
      assert texts(render!(body, %{"show" => false})) == ["End"]
    end

    test "text substituted into a copy is not processed again" do
      body = p("{{#items}}") <> p("{{name}}") <> p("{{/items}}")
      xml = render!(body, %{"items" => [%{"name" => "{{secret}}"}]})
      assert texts(xml) == ["{{secret}}"]
    end

    test "keeps the body's section properties last" do
      body =
        p("{{#items}}") <> p("{{name}}") <> p("{{/items}}") <> ~s(<w:sectPr><w:pgSz w:w="12240" w:h="15840"/></w:sectPr>)

      xml = render!(body, %{"items" => [%{"name" => "A"}]})
      assert xml =~ ~r{A</w:t></w:r></w:p><w:sectPr>}
    end

    test "repeats content in headers" do
      header = """
      <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
      <w:hdr xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">#{p("{{#tags}}")}#{p("{{tag}}")}#{p("{{/tags}}")}</w:hdr>
      """

      FixtureHelper.create_docx_with_parts(@template, p("Body"), %{"word/header1.xml" => header})
      assert :ok = Ootempl.render(@template, %{"tags" => [%{"tag" => "x"}, %{"tag" => "y"}]}, @output)
      {:ok, xml} = OotemplTestHelpers.extract_file_for_test(@output, "word/header1.xml")
      assert texts(xml) == ["x", "y"]
    end

    test "renders the same way from a loaded template" do
      body = p("{{#items}}") <> p("{{name}}") <> p("{{/items}}")
      FixtureHelper.create_docx_with_body(@template, body)
      {:ok, template} = Ootempl.load(@template)
      assert :ok = Ootempl.render(template, %{"items" => [%{"name" => "A"}, %{"name" => "B"}]}, @output)
      {:ok, xml} = OotemplTestHelpers.extract_file_for_test(@output, "word/document.xml")
      assert texts(xml) == ["A", "B"]
    end

    test "leaves table block markers to table processing" do
      table = """
      <w:tbl>
        <w:tr><w:tc>#{p("{{#items}}")}</w:tc></w:tr>
        <w:tr><w:tc>#{p("{{name}}")}</w:tc></w:tr>
        <w:tr><w:tc>#{p("{{/items}}")}</w:tc></w:tr>
      </w:tbl>
      """

      xml = render!(table, %{"items" => [%{"name" => "A"}, %{"name" => "B"}]})
      assert texts(xml) == ["A", "B"]
    end
  end

  describe "errors" do
    test "a marker sharing its paragraph with other text" do
      body = p("Items: {{#items}}") <> p("{{name}}") <> p("{{/items}}")

      assert {:error, {:file_processing_failed, "word/document.xml", {:section_marker_not_alone, "Items: {{#items}}"}}} =
               render(body, %{"items" => []})
    end

    test "unbalanced markers" do
      body = p("{{#items}}") <> p("{{name}}")

      assert {:error, {:file_processing_failed, _, {:section_validation_failed, "Unmatched {{#items}}" <> _}}} =
               render(body, %{"items" => []})
    end

    test "a list that is not in the data" do
      body = p("{{#items}}") <> p("x") <> p("{{/items}}")

      assert {:error, {:file_processing_failed, _, {:section_data_missing, "items", {:path_not_found, ["items"]}}}} =
               render(body, %{})
    end

    test "a value that is not a list" do
      body = p("{{#items}}") <> p("x") <> p("{{/items}}")
      assert {:error, {:file_processing_failed, _, {:section_not_a_list, "items"}}} = render(body, %{"items" => "x"})
    end

    test "an item that is not a map" do
      body = p("{{#items}}") <> p("x") <> p("{{/items}}")

      assert {:error, {:file_processing_failed, _, {:section_item_not_a_map, "items", 1}}} =
               render(body, %{"items" => [%{}, "x"]})
    end

    test "a placeholder in a copy that the item and enclosing data lack" do
      body = p("{{#items}}") <> p("{{missing}}") <> p("{{/items}}")
      assert {:error, %Ootempl.PlaceholderError{}} = render(body, %{"items" => [%{"name" => "A"}]})
    end
  end
end
