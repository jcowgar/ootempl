defmodule Ootempl.Section do
  @moduledoc """
  Repeating sections: `{{#list}}` ... `{{/list}}` around body content.

  A section repeats everything between its markers (paragraphs, tables, other
  sections) once per item of a list in the data. Each marker sits in a
  paragraph of its own, and both marker paragraphs are direct children of the
  same document part body (the document body, a header, or a footer):

      {{#claims}}
      Claim {{number}}
      | Line | Amount |   <- an ordinary table, rendered per claim
      {{/claims}}

  Each copy is rendered with the full pipeline (conditionals, tables,
  placeholders, Markdown, nested sections) against *scoped data*: the item's
  fields layered over the enclosing data, so `{{number}}` reads the item and
  `{{client.name}}` still reads the top level. An item field hides an
  enclosing field of the same name regardless of case or key type.

  The list is resolved with `Ootempl.DataAccess`, so it may be a dotted path
  (`{{#report.sections}}`), and its items must be maps. An empty or `nil`
  list removes the section.

  Block markers inside tables are not sections; they keep their table-row
  meaning (see `Ootempl.Block`).

  ## Processing

  Rendering a part works in three steps:

  1. `extract/1` replaces every outermost section with a placeholder node and
     returns the section bodies, so the rest of the pipeline never sees
     content that needs item-scoped data.
  2. The caller processes the part as usual. A conditional around a section
     can remove its placeholder, in which case the section is never rendered.
  3. `expand/4` renders each remaining placeholder's section once per item
     and splices the results in. Rendered copies are not processed again.
  """

  import Ootempl.Xml

  alias Ootempl.Block
  alias Ootempl.DataAccess

  require Record

  @containers [:"w:body", :"w:hdr", :"w:ftr"]
  @marker_pattern ~r/(?<!\\)\{\{([#\/])([a-zA-Z_][a-zA-Z0-9_]*(?:\.[a-zA-Z_][a-zA-Z0-9_]*)*)\}\}/
  @token :"ootempl:section"

  @type section :: %{key: String.t(), container: Ootempl.Xml.xml_element(), nodes: [Ootempl.Xml.xml_node()]}
  @type sections :: %{non_neg_integer() => section()}

  @typedoc "Renders a container element with the given data."
  @type render_fun :: (Ootempl.Xml.xml_element(), map() -> {:ok, Ootempl.Xml.xml_element()} | {:error, term()})

  @doc """
  Replaces every outermost section in `root` with a placeholder node.

  Returns `{:ok, root, sections}`, where `sections` maps each placeholder's id
  to the section's list key and body, or `{:error, reason}` where reason is
  one of:

  - `{:section_validation_failed, message}` - markers are unbalanced or
    mismatched
  - `{:section_marker_not_alone, paragraph_text}` - a marker shares its
    paragraph with other text or another marker
  """
  @spec extract(Ootempl.Xml.xml_element()) :: {:ok, Ootempl.Xml.xml_element(), sections()} | {:error, term()}
  def extract(root) do
    case extract_node(root, %{}) do
      {:ok, root, sections} -> {:ok, root, sections}
      {:error, _reason} = error -> error
    end
  end

  @doc """
  Renders the sections extracted by `extract/1` and splices them into `root`.

  `render` renders one copy: it receives the section body wrapped in its
  original container element and the copy's scoped data.

  Returns `{:ok, root}` or `{:error, reason}`, where reason is the render
  function's error or one of:

  - `{:section_data_missing, key, reason}` - the list could not be resolved
  - `{:section_not_a_list, key}` - the value is not a list
  - `{:section_item_not_a_map, key, index}` - an item is not a map
  """
  @spec expand(Ootempl.Xml.xml_element(), sections(), map(), render_fun()) ::
          {:ok, Ootempl.Xml.xml_element()} | {:error, term()}
  def expand(root, sections, _data, _render) when map_size(sections) == 0, do: {:ok, root}

  def expand(root, sections, data, render) do
    case expand_children(xmlElement(root, :content), sections, data, render) do
      {:ok, content} -> {:ok, xmlElement(root, content: content)}
      {:error, _reason} = error -> error
    end
  end

  @doc """
  Returns `data` with `item`'s fields layered over it.

  Enclosing keys that match an item key case-insensitively (as a string or an
  atom) are dropped first, so data lookups resolve to the item's value instead
  of reporting conflicting keys.
  """
  @spec scope(map(), map()) :: map()
  def scope(data, item) do
    data = plain_map(data)
    item = plain_map(item)
    shadowed = MapSet.new(Map.keys(item), &normalized_key/1)

    data
    |> Map.reject(fn {key, _value} -> MapSet.member?(shadowed, normalized_key(key)) end)
    |> Map.merge(item)
  end

  # Extraction

  defp extract_node(node, sections) do
    cond do
      not Record.is_record(node, :xmlElement) ->
        {:ok, node, sections}

      xmlElement(node, :name) in @containers ->
        extract_container(node, sections)

      xmlElement(node, :name) in [:"w:p", :"w:tbl"] ->
        {:ok, node, sections}

      true ->
        extract_children(node, sections)
    end
  end

  defp extract_children(node, sections) do
    result =
      node
      |> xmlElement(:content)
      |> Enum.reduce_while({:ok, [], sections}, fn child, {:ok, acc, sections} ->
        case extract_node(child, sections) do
          {:ok, child, sections} -> {:cont, {:ok, [child | acc], sections}}
          {:error, _reason} = error -> {:halt, error}
        end
      end)

    case result do
      {:ok, content, sections} -> {:ok, xmlElement(node, content: Enum.reverse(content)), sections}
      {:error, _reason} = error -> error
    end
  end

  defp extract_container(container, sections) do
    children = xmlElement(container, :content)
    markers = children |> Enum.with_index() |> Enum.flat_map(&child_marker/1)

    with :ok <- check_alone(markers),
         :ok <- check_pairs(markers) do
      {content, sections} = cut_sections(children, outermost(markers), container, sections)
      {:ok, xmlElement(container, content: content), sections}
    end
  end

  # The section marker in a direct child paragraph, with the child's index.
  defp child_marker({child, index}) do
    if paragraph?(child) do
      text = paragraph_text(child)

      case detect_markers(text) do
        [] -> []
        found -> [%{index: index, text: text, markers: found}]
      end
    else
      []
    end
  end

  defp check_alone(markers) do
    case Enum.find(markers, &(not alone?(&1))) do
      nil -> :ok
      %{text: text} -> {:error, {:section_marker_not_alone, String.trim(text)}}
    end
  end

  defp alone?(%{markers: [marker], text: text}) do
    rest = binary_part(text, 0, marker.position) <> binary_part(text, marker.stop, byte_size(text) - marker.stop)
    String.trim(rest) == ""
  end

  defp alone?(_paragraph), do: false

  defp check_pairs(markers) do
    case markers |> Enum.map(&hd(&1.markers)) |> Block.validate_pairs() do
      :ok -> :ok
      {:error, message} -> {:error, {:section_validation_failed, message}}
    end
  end

  # {key, open_index, close_index} of each outermost section, in order.
  defp outermost(markers) do
    {sections, _depth, _open} =
      Enum.reduce(markers, {[], 0, nil}, fn %{index: index, markers: [marker]}, {acc, depth, open} ->
        case {marker.type, depth} do
          {:open, 0} -> {acc, 1, {marker.list_key, index}}
          {:open, depth} -> {acc, depth + 1, open}
          {:close, 1} -> {[{elem(open, 0), elem(open, 1), index} | acc], 0, nil}
          {:close, depth} -> {acc, depth - 1, open}
        end
      end)

    Enum.reverse(sections)
  end

  # Replaces each section's marker paragraphs and body with a token node.
  defp cut_sections(children, spans, container, sections) do
    {content, sections, _position} =
      Enum.reduce(spans, {[], sections, 0}, fn {key, open, close}, {acc, sections, position} ->
        id = map_size(sections)
        before = Enum.slice(children, position, open - position)
        body = Enum.slice(children, open + 1, close - open - 1)
        section = %{key: key, container: xmlElement(container, content: []), nodes: body}
        {[acc, before, [token(id)]], Map.put(sections, id, section), close + 1}
      end)

    rest = Enum.drop(children, position_after(spans))
    {List.flatten([content, rest]), sections}
  end

  defp position_after([]), do: 0
  defp position_after(spans), do: spans |> List.last() |> elem(2) |> Kernel.+(1)

  defp token(id) do
    xmlElement(name: @token, expanded_name: @token, attributes: [], content: [], pos: id)
  end

  # Expansion

  defp expand_children(nodes, sections, data, render) do
    nodes
    |> Enum.reduce_while({:ok, []}, fn node, {:ok, acc} ->
      case expand_node(node, sections, data, render) do
        {:ok, expanded} -> {:cont, {:ok, [acc, expanded]}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, nodes} -> {:ok, List.flatten(nodes)}
      error -> error
    end
  end

  defp expand_node(node, sections, data, render) do
    cond do
      token?(node) ->
        render_section(Map.fetch!(sections, xmlElement(node, :pos)), data, render)

      Record.is_record(node, :xmlElement) and xmlElement(node, :name) not in [:"w:p", :"w:tbl"] ->
        case expand_children(xmlElement(node, :content), sections, data, render) do
          {:ok, content} -> {:ok, [xmlElement(node, content: content)]}
          error -> error
        end

      true ->
        {:ok, [node]}
    end
  end

  defp render_section(section, data, render) do
    with {:ok, items} <- fetch_items(section.key, data) do
      items
      |> Enum.with_index()
      |> Enum.reduce_while({:ok, []}, fn {item, index}, {:ok, acc} ->
        case render_copy(section, item, index, data, render) do
          {:ok, nodes} -> {:cont, {:ok, [acc, nodes]}}
          {:error, _reason} = error -> {:halt, error}
        end
      end)
      |> case do
        {:ok, nodes} -> {:ok, List.flatten(nodes)}
        error -> error
      end
    end
  end

  defp render_copy(section, item, index, data, render) do
    if is_map(item) do
      case render.(xmlElement(section.container, content: section.nodes), scope(data, item)) do
        {:ok, rendered} -> {:ok, xmlElement(rendered, :content)}
        {:error, _reason} = error -> error
      end
    else
      {:error, {:section_item_not_a_map, section.key, index}}
    end
  end

  defp fetch_items(key, data) do
    case DataAccess.get_raw_value(data, String.split(key, ".")) do
      {:ok, nil} -> {:ok, []}
      {:ok, items} when is_list(items) -> {:ok, items}
      {:ok, _other} -> {:error, {:section_not_a_list, key}}
      {:error, reason} -> {:error, {:section_data_missing, key, reason}}
    end
  end

  # Helpers

  defp token?(node), do: Record.is_record(node, :xmlElement) and xmlElement(node, :name) == @token

  # Section markers in `text`, with byte positions. Unlike table block
  # markers, the list key may be a dotted path.
  defp detect_markers(text) do
    @marker_pattern
    |> Regex.scan(text, return: :index)
    |> Enum.map(fn [{position, length}, {kind, 1}, {key_start, key_length}] ->
      %{
        type: if(binary_part(text, kind, 1) == "#", do: :open, else: :close),
        list_key: binary_part(text, key_start, key_length),
        position: position,
        stop: position + length
      }
    end)
  end

  defp paragraph?(node), do: Record.is_record(node, :xmlElement) and xmlElement(node, :name) == :"w:p"

  # Text of a paragraph's <w:t> elements, excluding nested paragraphs.
  defp paragraph_text(element) do
    element
    |> xmlElement(:content)
    |> Enum.map_join(fn node ->
      cond do
        not Record.is_record(node, :xmlElement) -> ""
        xmlElement(node, :name) == :"w:t" -> text_of(node)
        xmlElement(node, :name) == :"w:p" -> ""
        true -> paragraph_text(node)
      end
    end)
  end

  defp text_of(text_element) do
    text_element
    |> xmlElement(:content)
    |> Enum.filter(&Record.is_record(&1, :xmlText))
    |> Enum.map_join(&List.to_string(xmlText(&1, :value)))
  end

  defp plain_map(value) when is_struct(value), do: Map.from_struct(value)
  defp plain_map(value) when is_map(value), do: value

  defp normalized_key(key) when is_atom(key), do: key |> Atom.to_string() |> String.downcase()
  defp normalized_key(key) when is_binary(key), do: String.downcase(key)
  defp normalized_key(key), do: key
end
