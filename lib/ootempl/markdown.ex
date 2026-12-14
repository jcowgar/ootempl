defmodule Ootempl.Markdown do
  @moduledoc """
  Markdown insertion: `{{markdown key}}` renders a Markdown string from the
  data as Word content.

  The marker must be the only content of its paragraph. That paragraph is
  replaced by the rendered blocks, so the Markdown can contain headings,
  lists, tables and code blocks:

      {{markdown guide}}

  `key` is resolved with `Ootempl.DataAccess`, so it may be a dotted path and
  matches case-insensitively. A `nil` or empty value removes the paragraph.

  ## Supported Markdown

  GitHub-flavored Markdown, parsed with `EarmarkParser`:

  - headings (`#` to `######`)
  - paragraphs, with **bold**, *italic*, ~~strikethrough~~, `inline code`,
    hard line breaks, and links (rendered as the link text followed by the
    URL in parentheses when the two differ; links are not clickable)
  - ordered and unordered lists, nested to any depth, with paragraphs and
    code blocks inside items
  - fenced and indented code blocks, in a monospaced font with line breaks
    and indentation kept
  - tables, with column alignment, columns sized to their content, rows
    that do not split across pages, and a header row that repeats on each
    page
  - block quotes and horizontal rules

  Raw HTML is rendered as its text. Images are rendered as their alt text.

  ## Styles

  Rendered content uses paragraph and table styles from the template, chosen
  with the `:markdown` option of `Ootempl.render/4`:

      Ootempl.render("template.docx", data, "out.docx",
        markdown: [heading_1: "Heading2", heading_2: "Heading3", code_font: "Courier New"]
      )

  #{"Options (style values are style IDs as they appear in the template's `styles.xml`):"}

  - `:heading_1` ... `:heading_6` - heading paragraph styles (default
    `"Heading1"` ... `"Heading6"`)
  - `:paragraph` - body paragraph style (default `nil`, the template's
    default paragraph style)
  - `:list_paragraph` - list item style (default `"ListParagraph"`)
  - `:code_block` - code block paragraph style (default `nil`)
  - `:block_quote` - block quote paragraph style (default `nil`)
  - `:table` - table style (default `nil`: single-line borders are drawn
    instead)
  - `:table_header_fill` - header row background, hex RGB (default `nil`)
  - `:table_header_color` - header row text color, hex RGB (default `nil`)
  - `:code_font` - code font (default `"Consolas"`)
  - `:code_fill` - code background, hex RGB (default `"F2F2F2"`)
  - `:code_size` - code font size in half-points, e.g. `18` for 9 pt
    (default `nil`, the surrounding size)
  - `:table_size` - table text size in half-points (default `nil`)
  - `:spacing_after` - space after body paragraphs, lists and code blocks,
    and before a paragraph that follows a table, in twentieths of a point,
    e.g. `120` for 6 pt (default `nil`, the paragraph style's spacing)

  A style ID the template does not define falls back to Word's default
  paragraph style.
  """

  import Ootempl.Xml

  alias Ootempl.DataAccess

  require Record

  @w_ns "http://schemas.openxmlformats.org/wordprocessingml/2006/main"
  @options_key {__MODULE__, :options}

  @defaults %{
    heading_1: "Heading1",
    heading_2: "Heading2",
    heading_3: "Heading3",
    heading_4: "Heading4",
    heading_5: "Heading5",
    heading_6: "Heading6",
    paragraph: nil,
    list_paragraph: "ListParagraph",
    code_block: nil,
    block_quote: nil,
    table: nil,
    table_header_fill: nil,
    table_header_color: nil,
    code_font: "Consolas",
    code_fill: "F2F2F2",
    code_size: nil,
    table_size: nil,
    spacing_after: nil
  }

  # Twentieths of a point: list indent per level, block quote indent, and the
  # width a table spreads its columns over (6.5 inches).
  @list_indent 360
  @quote_indent 720
  @table_width 9360
  # Approximate width of one character in a table cell, and the cell's left
  # and right margins together.
  @char_width 110
  @cell_margins 200

  @marker_pattern ~r/\{\{\s*markdown\s+([a-zA-Z_][a-zA-Z0-9_]*(?:\.[a-zA-Z_0-9][a-zA-Z0-9_]*)*)\s*\}\}/i
  @marker_hint ~r/\{\{\s*markdown\b/i

  @type options :: keyword()

  @doc """
  Runs `fun` with the given Markdown options active for the current process.

  Raises `ArgumentError` for an unknown option.
  """
  @spec with_options(options() | nil, (-> result)) :: result when result: term()
  def with_options(options, fun) when is_function(fun, 0) do
    resolved = resolve_options(options || [])
    previous = Process.get(@options_key)
    Process.put(@options_key, resolved)

    try do
      fun.()
    after
      if previous, do: Process.put(@options_key, previous), else: Process.delete(@options_key)
    end
  end

  @doc """
  Replaces every `{{markdown key}}` paragraph in `root` with the rendered
  Markdown.

  Returns `{:ok, root}` or `{:error, reason}`, where reason is one of:

  - `{:markdown_marker_not_alone, paragraph_text}` - the marker shares its
    paragraph with other text
  - `{:markdown_data_missing, key, reason}` - the key could not be resolved
  - `{:markdown_not_a_string, key}` - the value is not a string
  - `{:markdown_parse_failed, key, messages}` - the Markdown could not be
    parsed
  """
  @spec process(Ootempl.Xml.xml_element(), map()) :: {:ok, Ootempl.Xml.xml_element()} | {:error, term()}
  def process(root, data) do
    root
    |> paragraphs([])
    |> Enum.filter(fn {_path, paragraph} -> Regex.match?(@marker_hint, paragraph_text(paragraph)) end)
    |> Enum.reverse()
    |> Enum.reduce_while({:ok, root}, fn {path, paragraph}, {:ok, root} ->
      case render_marker(paragraph, data) do
        {:ok, nodes} -> {:cont, {:ok, splice(root, path, nodes)}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  @doc """
  Renders Markdown as WordprocessingML block elements (`<w:p>` and
  `<w:tbl>`), using the active options (see `with_options/2`).

  Returns `{:ok, nodes}` or `{:error, {:markdown_parse_failed, messages}}`.
  """
  @spec to_nodes(String.t()) :: {:ok, [Ootempl.Xml.xml_element()]} | {:error, term()}
  def to_nodes(markdown) when is_binary(markdown) do
    case EarmarkParser.as_ast(markdown, gfm: true, gfm_tables: true, breaks: false) do
      {:ok, ast, _warnings} -> {:ok, ast |> blocks(options(), %{depth: 0, quote: 0}) |> parse_fragment()}
      {:error, _ast, messages} -> {:error, {:markdown_parse_failed, Enum.map(messages, &message_text/1)}}
    end
  end

  # Marker handling

  defp render_marker(paragraph, data) do
    text = paragraph |> paragraph_text() |> String.trim()

    case Regex.run(@marker_pattern, text) do
      [^text, key] -> render_key(key, data)
      _other -> {:error, {:markdown_marker_not_alone, text}}
    end
  end

  defp render_key(key, data) do
    case DataAccess.get_raw_value(data, String.split(key, ".")) do
      {:ok, nil} ->
        {:ok, []}

      {:ok, markdown} when is_binary(markdown) ->
        case to_nodes(markdown) do
          {:ok, nodes} -> {:ok, nodes}
          {:error, {:markdown_parse_failed, messages}} -> {:error, {:markdown_parse_failed, key, messages}}
        end

      {:ok, _other} ->
        {:error, {:markdown_not_a_string, key}}

      {:error, reason} ->
        {:error, {:markdown_data_missing, key, reason}}
    end
  end

  defp message_text({_severity, line, message}), do: "line #{line}: #{message}"
  defp message_text(other), do: inspect(other)

  # Replaces the paragraph at `path` with `nodes`. A table cell must end with a
  # paragraph, so one is added when the cell would otherwise end with a table
  # or hold none.
  defp splice(root, path, nodes) do
    {parent_path, [index]} = Enum.split(path, -1)

    update_at(root, parent_path, fn parent ->
      {before, [_marker | rest]} = parent |> xmlElement(:content) |> Enum.split(index)
      content = before ++ nodes ++ rest
      xmlElement(parent, content: ensure_cell_paragraph(parent, content))
    end)
  end

  defp ensure_cell_paragraph(parent, content) do
    last_block = content |> Enum.filter(&(named?(&1, :"w:p") or named?(&1, :"w:tbl"))) |> List.last()

    if named?(parent, :"w:tc") and (last_block == nil or named?(last_block, :"w:tbl")),
      do: content ++ parse_fragment(["<w:p/>"]),
      else: content
  end

  # Block rendering. Each function returns iodata of XML elements.

  # Each block learns whether it follows a table, so it can keep its distance.
  defp blocks(nodes, opts, ctx) do
    {xml, _after_table?} =
      Enum.map_reduce(nodes, false, fn node, after_table? ->
        {block(node, opts, Map.put(ctx, :after_table, after_table?)), match?({"table", _, _, _}, node)}
      end)

    xml
  end

  defp block({"h" <> level, _attrs, children, _meta}, opts, ctx) when level in ~w(1 2 3 4 5 6) do
    style = Map.fetch!(opts, String.to_existing_atom("heading_" <> level))
    paragraph([style: style, ind: quote_ind(ctx)], inline(children, opts))
  end

  defp block({"p", _attrs, children, _meta}, opts, ctx), do: body_paragraph(children, opts, ctx)
  defp block({"ul", _attrs, items, _meta}, opts, ctx), do: list(items, :bullet, 1, opts, ctx)
  defp block({"ol", attrs, items, _meta}, opts, ctx), do: list(items, :number, start(attrs), opts, ctx)
  defp block({"pre", _attrs, children, _meta}, opts, ctx), do: code_block(text_content(children), opts, ctx)
  defp block({"table", _attrs, children, _meta}, opts, _ctx), do: table(children, opts)

  defp block({"blockquote", _attrs, children, _meta}, opts, ctx),
    do: blocks(children, opts, %{ctx | quote: ctx.quote + 1})

  defp block({"hr", _attrs, _children, _meta}, opts, ctx),
    do: paragraph([border_bottom: true, ind: quote_ind(ctx), before: before(ctx, opts)], [])

  defp block({_tag, _attrs, children, _meta}, opts, ctx), do: body_paragraph(children, opts, ctx)
  defp block(text, opts, ctx) when is_binary(text), do: body_paragraph([text], opts, ctx)

  defp body_paragraph(children, opts, %{quote: quote} = ctx) do
    style = if quote > 0, do: opts.block_quote || opts.paragraph, else: opts.paragraph

    props = [
      style: style,
      ind: quote_ind(ctx),
      border_left: quote > 0,
      before: before(ctx, opts),
      after: opts.spacing_after
    ]

    paragraph(props, inline(children, opts))
  end

  defp before(ctx, opts), do: if(Map.get(ctx, :after_table), do: opts.spacing_after)

  # Lists: the first paragraph of an item carries its bullet or number and a
  # hanging indent; the item's other blocks are indented to match.
  defp list(items, kind, first, opts, ctx) do
    items
    |> Enum.with_index(first)
    |> Enum.map(fn {item, number} ->
      ctx = if number == first, do: ctx, else: Map.put(ctx, :after_table, false)

      case item do
        {"li", _attrs, children, _meta} -> list_item(children, label(kind, number, ctx.depth), opts, ctx)
        other -> block(other, opts, ctx)
      end
    end)
  end

  defp list_item([], label, opts, ctx), do: list_paragraph([], label, false, item_left(ctx), opts, ctx)

  defp list_item(children, label, opts, ctx) do
    left = item_left(ctx)
    inner = %{ctx | depth: ctx.depth + 1, after_table: false}

    {xml, _labelled?} =
      children
      |> group_inline()
      |> Enum.map_reduce(false, fn group, labelled? ->
        {item_group(group, label, labelled?, left, opts, ctx, inner), true}
      end)

    xml
  end

  defp item_group({:inline, nodes}, label, labelled?, left, opts, ctx, _inner),
    do: list_paragraph(nodes, label, labelled?, left, opts, ctx)

  defp item_group({:block, {"p", _attrs, nodes, _meta}}, label, labelled?, left, opts, ctx, _inner),
    do: list_paragraph(nodes, label, labelled?, left, opts, ctx)

  # A block that opens an item (e.g. a code block) gets an empty labelled
  # paragraph before it, so the item still shows its bullet or number.
  defp item_group({:block, node}, label, labelled?, left, opts, ctx, inner) do
    lead = if labelled?, do: [], else: list_paragraph([], label, false, left, opts, ctx)
    [lead, block(node, opts, inner)]
  end

  defp item_left(ctx), do: (ctx.depth + 1) * @list_indent + quote_left(ctx)

  defp list_paragraph(nodes, label, labelled?, left, opts, ctx) do
    {ind, prefix, before} =
      if labelled?,
        do: {{left, 0}, [], nil},
        else: {{left, @list_indent}, [run(label, [], opts), "<w:r><w:tab/></w:r>"], before(ctx, opts)}

    props = [style: opts.list_paragraph, ind: ind, before: before, after: opts.spacing_after]
    paragraph(props, [prefix, inline(nodes, opts)])
  end

  # Consecutive inline nodes of a list item form one paragraph.
  defp group_inline(children) do
    children
    |> Enum.chunk_by(&block_node?/1)
    |> Enum.flat_map(fn [first | _] = chunk ->
      if block_node?(first), do: Enum.map(chunk, &{:block, &1}), else: [{:inline, chunk}]
    end)
  end

  defp block_node?({tag, _attrs, _children, _meta}), do: tag in ~w(p ul ol pre table blockquote hr h1 h2 h3 h4 h5 h6)

  defp block_node?(_text), do: false

  defp label(:bullet, _number, depth), do: Enum.at(["•", "◦", "▪"], rem(depth, 3))
  defp label(:number, number, _depth), do: "#{number}."

  defp start(attrs) do
    with {_key, value} <- List.keyfind(attrs, "start", 0),
         {number, ""} <- Integer.parse(value) do
      number
    else
      _ -> 1
    end
  end

  defp code_block(code, opts, ctx) do
    lines =
      code
      |> String.trim_trailing("\n")
      |> String.split("\n")
      |> Enum.map(&code_line(&1, opts))
      |> Enum.intersperse("<w:r><w:br/></w:r>")

    left = ctx.depth * @list_indent + quote_left(ctx)

    props = [
      style: opts.code_block,
      fill: opts.code_fill,
      ind: {left, 0},
      before: before(ctx, opts),
      after: opts.spacing_after
    ]

    paragraph(props, lines)
  end

  defp code_line(line, opts) do
    line
    |> String.split("\t")
    |> Enum.map(&code_run(&1, opts))
    |> Enum.intersperse(["<w:r>", code_rpr(opts), "<w:tab/></w:r>"])
  end

  defp code_run("", _opts), do: []
  defp code_run(text, opts), do: ["<w:r>", code_rpr(opts), text_element(text), "</w:r>"]

  defp code_rpr(opts), do: ["<w:rPr>", code_font(opts), size(opts.code_size), "</w:rPr>"]

  defp size(nil), do: ""
  defp size(half_points), do: ~s(<w:sz w:val="#{half_points}"/><w:szCs w:val="#{half_points}"/>)

  # Tables

  defp table(children, opts) do
    {head, body} = table_rows(children)
    columns = (head ++ body) |> Enum.map(&length/1) |> Enum.max(fn -> 0 end)

    if columns == 0 do
      []
    else
      widths = column_widths(head ++ body, columns)

      [
        "<w:tbl>",
        table_properties(opts),
        "<w:tblGrid>",
        Enum.map(widths, &~s(<w:gridCol w:w="#{&1}"/>)),
        "</w:tblGrid>",
        Enum.map(head, &table_row(&1, widths, true, opts)),
        Enum.map(body, &table_row(&1, widths, false, opts)),
        "</w:tbl>"
      ]
    end
  end

  # Column widths: each column first gets room for its longest word, so no
  # word breaks mid-way; the rest of the width is shared in proportion to each
  # column's longest cell text, capped so a long column cannot crowd out the
  # others.
  defp column_widths(rows, columns) do
    texts = for column <- 0..(columns - 1), do: Enum.map(rows, &cell_text(Enum.at(&1, column)))

    minimums =
      Enum.map(texts, fn column -> column |> longest_word() |> Kernel.*(@char_width) |> Kernel.+(@cell_margins) end)

    weights = Enum.map(texts, fn column -> column |> Enum.map(&String.length/1) |> Enum.max() |> min(60) |> max(1) end)
    spare = @table_width - Enum.sum(minimums)

    if spare > 0 do
      total = Enum.sum(weights)
      Enum.zip_with(minimums, weights, &(&1 + div(spare * &2, total)))
    else
      total = Enum.sum(minimums)
      Enum.map(minimums, &div(&1 * @table_width, total))
    end
  end

  defp longest_word(texts) do
    texts |> Enum.flat_map(&String.split/1) |> Enum.map(&String.length/1) |> Enum.max(fn -> 0 end)
  end

  defp cell_text(nil), do: ""
  defp cell_text({_tag, _attrs, children, _meta}), do: text_content(children)

  defp table_rows(children) do
    Enum.reduce(children, {[], []}, fn
      {"thead", _attrs, rows, _meta}, {head, body} -> {head ++ Enum.map(rows, &cells/1), body}
      {"tbody", _attrs, rows, _meta}, {head, body} -> {head, body ++ Enum.map(rows, &cells/1)}
      {"tr", _attrs, _cells, _meta} = row, {head, body} -> {head, body ++ [cells(row)]}
      _other, acc -> acc
    end)
  end

  defp cells({"tr", _attrs, cells, _meta}), do: Enum.filter(cells, &match?({tag, _, _, _} when tag in ["th", "td"], &1))
  defp cells(_other), do: []

  defp table_properties(opts) do
    style = if opts.table, do: ~s(<w:tblStyle w:val="#{escape(opts.table)}"/>), else: ""

    borders =
      if opts.table do
        ""
      else
        sides =
          Enum.map(
            ~w(top left bottom right insideH insideV),
            &~s(<w:#{&1} w:val="single" w:sz="4" w:space="0" w:color="auto"/>)
          )

        ["<w:tblBorders>", sides, "</w:tblBorders>"]
      end

    [
      "<w:tblPr>",
      style,
      ~s(<w:tblW w:w="5000" w:type="pct"/>),
      borders,
      ~s(<w:tblCellMar><w:top w:w="40" w:type="dxa"/><w:left w:w="100" w:type="dxa"/>),
      ~s(<w:bottom w:w="40" w:type="dxa"/><w:right w:w="100" w:type="dxa"/></w:tblCellMar>),
      ~s(<w:tblLook w:val="04A0" w:firstRow="1" w:lastRow="0" w:firstColumn="1" w:lastColumn="0" w:noHBand="0" w:noVBand="1"/>),
      "</w:tblPr>"
    ]
  end

  defp table_row(cells, widths, header?, opts) do
    padding = List.duplicate({"td", [], [], %{}}, length(widths) - length(cells))
    # Rows never split across pages; the header row repeats on each page.
    row_properties =
      if header?, do: "<w:trPr><w:cantSplit/><w:tblHeader/></w:trPr>", else: "<w:trPr><w:cantSplit/></w:trPr>"

    cells =
      cells
      |> Kernel.++(padding)
      |> Enum.zip(widths)
      |> Enum.map(fn {cell, width} -> table_cell(cell, width, header?, opts) end)

    ["<w:tr>", row_properties, cells, "</w:tr>"]
  end

  defp table_cell({_tag, attrs, children, _meta}, width, header?, opts) do
    fill =
      if header? and opts.table_header_fill,
        do: ~s(<w:shd w:val="clear" w:color="auto" w:fill="#{escape(opts.table_header_fill)}"/>),
        else: ""

    marks = if header?, do: [:bold], else: []
    text_color = if header?, do: opts.table_header_color

    [
      "<w:tc>",
      ~s(<w:tcPr><w:tcW w:w="#{width}" w:type="dxa"/>),
      fill,
      "</w:tcPr>",
      paragraph(
        [jc: alignment(attrs)],
        inline(children, Map.merge(opts, %{text_color: text_color, run_size: opts.table_size}), marks)
      ),
      "</w:tc>"
    ]
  end

  defp alignment(attrs) do
    case List.keyfind(attrs, "style", 0) do
      {_key, style} ->
        cond do
          style =~ "center" -> "center"
          style =~ "right" -> "right"
          true -> nil
        end

      nil ->
        nil
    end
  end

  # Inline rendering: runs with bold/italic/strike/code/link formatting.

  defp inline(nodes, opts, marks \\ []) do
    Enum.map(nodes, &inline_node(&1, opts, marks))
  end

  defp inline_node(text, opts, marks) when is_binary(text) do
    text |> String.replace(~r/\s*\n\s*/, " ") |> run(marks, opts)
  end

  defp inline_node({"strong", _attrs, children, _meta}, opts, marks), do: inline(children, opts, [:bold | marks])
  defp inline_node({"em", _attrs, children, _meta}, opts, marks), do: inline(children, opts, [:italic | marks])
  defp inline_node({"del", _attrs, children, _meta}, opts, marks), do: inline(children, opts, [:strike | marks])

  defp inline_node({"code", _attrs, children, _meta}, opts, marks), do: run(text_content(children), [:code | marks], opts)

  defp inline_node({"br", _attrs, _children, _meta}, _opts, _marks), do: "<w:r><w:br/></w:r>"

  defp inline_node({"a", attrs, children, _meta}, opts, marks) do
    href = attrs |> List.keyfind("href", 0) |> then(&(&1 && elem(&1, 1)))
    linked = inline(children, opts, [:link | marks])

    if href && href != text_content(children),
      do: [linked, run(" (#{href})", marks, opts)],
      else: linked
  end

  defp inline_node({"img", attrs, _children, _meta}, opts, marks) do
    case List.keyfind(attrs, "alt", 0) do
      {_key, alt} -> run(alt, marks, opts)
      nil -> []
    end
  end

  defp inline_node({_tag, _attrs, children, _meta}, opts, marks), do: inline(children, opts, marks)

  defp run("", _marks, _opts), do: []

  defp run(text, marks, opts) do
    ["<w:r>", run_properties(marks, opts), text_element(text), "</w:r>"]
  end

  # Child order follows CT_RPr in the WordprocessingML schema.
  defp run_properties(marks, opts) do
    code? = :code in marks
    link? = :link in marks

    properties = [
      code? && code_font(opts),
      mark(marks, :bold, "<w:b/>"),
      mark(marks, :italic, "<w:i/>"),
      mark(marks, :strike, "<w:strike/>"),
      color(link?, opts),
      run_size(code?, opts),
      link? && ~s(<w:u w:val="single"/>),
      code_shading(code?, opts)
    ]

    case Enum.filter(properties, & &1) do
      [] -> ""
      present -> ["<w:rPr>", present, "</w:rPr>"]
    end
  end

  defp mark(marks, mark, xml), do: mark in marks && xml

  defp code_font(opts) do
    font = escape(opts.code_font)
    ~s(<w:rFonts w:ascii="#{font}" w:hAnsi="#{font}" w:cs="#{font}"/>)
  end

  defp run_size(code?, opts) do
    case (code? && opts.code_size) || Map.get(opts, :run_size) do
      nil -> false
      half_points -> size(half_points)
    end
  end

  # Inline code is not shaded on colored text (e.g. a header row), where the
  # light background would hide it.
  defp code_shading(true, %{code_fill: fill} = opts) when fill != nil do
    Map.get(opts, :text_color) == nil && ~s(<w:shd w:val="clear" w:color="auto" w:fill="#{escape(fill)}"/>)
  end

  defp code_shading(_code?, _opts), do: false

  # Links are blue; header cells may set their own text color.
  defp color(true, _opts), do: ~s(<w:color w:val="0563C1"/>)

  defp color(false, opts) do
    case Map.get(opts, :text_color) do
      nil -> false
      color -> ~s(<w:color w:val="#{escape(color)}"/>)
    end
  end

  defp text_element(text), do: [~s(<w:t xml:space="preserve">), escape(text), "</w:t>"]

  # Paragraphs. Child order of <w:pPr> follows CT_PPr in the schema.
  defp paragraph(props, runs) do
    style = props[:style] && ~s(<w:pStyle w:val="#{escape(props[:style])}"/>)

    borders =
      case {props[:border_left], props[:border_bottom]} do
        {true, _} -> ~s(<w:pBdr><w:left w:val="single" w:sz="12" w:space="8" w:color="BFBFBF"/></w:pBdr>)
        {_, true} -> ~s(<w:pBdr><w:bottom w:val="single" w:sz="6" w:space="1" w:color="auto"/></w:pBdr>)
        _ -> nil
      end

    fill = props[:fill] && ~s(<w:shd w:val="clear" w:color="auto" w:fill="#{escape(props[:fill])}"/>)
    spacing = spacing(props[:before], props[:after])
    ind = indentation(props[:ind])
    jc = props[:jc] && ~s(<w:jc w:val="#{props[:jc]}"/>)

    case Enum.filter([style, borders, fill, spacing, ind, jc], & &1) do
      [] -> ["<w:p>", runs, "</w:p>"]
      present -> ["<w:p><w:pPr>", present, "</w:pPr>", runs, "</w:p>"]
    end
  end

  defp spacing(nil, nil), do: nil

  defp spacing(space_before, space_after) do
    attrs = [space_before && ~s( w:before="#{space_before}"), space_after && ~s( w:after="#{space_after}")]
    ["<w:spacing", Enum.filter(attrs, & &1), "/>"]
  end

  defp indentation(nil), do: nil
  defp indentation({0, 0}), do: nil
  defp indentation({left, 0}), do: ~s(<w:ind w:left="#{left}"/>)
  defp indentation({left, hanging}), do: ~s(<w:ind w:left="#{left}" w:hanging="#{hanging}"/>)

  defp quote_left(%{quote: quote}), do: quote * @quote_indent
  defp quote_ind(ctx), do: {quote_left(ctx), 0}

  # Helpers

  defp parse_fragment(iodata) do
    xml = IO.iodata_to_binary([~s(<w:body xmlns:w="#{@w_ns}">), iodata, "</w:body>"])
    {:ok, body} = Ootempl.Xml.parse(xml)
    body |> xmlElement(:content) |> Enum.filter(&Record.is_record(&1, :xmlElement))
  end

  defp text_content(nodes) when is_list(nodes), do: Enum.map_join(nodes, &text_content/1)
  defp text_content(text) when is_binary(text), do: text
  defp text_content({_tag, _attrs, children, _meta}), do: text_content(children)

  defp escape(text) do
    text
    |> to_string()
    |> String.replace("&", "&amp;")
    |> String.replace("<", "&lt;")
    |> String.replace(">", "&gt;")
    |> String.replace("\"", "&quot;")
  end

  defp options, do: Process.get(@options_key) || @defaults

  defp resolve_options(options) do
    Enum.reduce(options, @defaults, fn {key, value}, acc ->
      if Map.has_key?(@defaults, key),
        do: Map.put(acc, key, value),
        else: raise(ArgumentError, "unknown Markdown option #{inspect(key)}")
    end)
  end

  # Every paragraph with its path from `root`, not descending into
  # paragraphs (text box content stays with its anchor paragraph).
  defp paragraphs(node, path) do
    node
    |> xmlElement(:content)
    |> Enum.with_index()
    |> Enum.flat_map(fn {child, i} ->
      cond do
        named?(child, :"w:p") -> [{path ++ [i], child}]
        Record.is_record(child, :xmlElement) -> paragraphs(child, path ++ [i])
        true -> []
      end
    end)
  end

  defp paragraph_text(element) do
    element
    |> xmlElement(:content)
    |> Enum.map_join(fn node ->
      cond do
        named?(node, :"w:t") -> node |> xmlElement(:content) |> Enum.map_join(&xml_text/1)
        named?(node, :"w:p") or not Record.is_record(node, :xmlElement) -> ""
        true -> paragraph_text(node)
      end
    end)
  end

  defp xml_text(node) do
    if Record.is_record(node, :xmlText), do: node |> xmlText(:value) |> List.to_string(), else: ""
  end

  defp update_at(node, [], fun), do: fun.(node)

  defp update_at(node, [i | rest], fun) do
    xmlElement(node, content: List.update_at(xmlElement(node, :content), i, &update_at(&1, rest, fun)))
  end

  defp named?(node, name), do: Record.is_record(node, :xmlElement) and xmlElement(node, :name) == name
end
