# Ootempl

Office Open XML document templating library for Elixir. Generate customized Word documents by replacing placeholders in templates with dynamic data.

## Features

- **Simple Placeholder Replacement** - Use `{{variable}}` syntax in Word templates
- **Nested Data Access** - Access nested data with `{{customer.name}}` notation
- **Conditional Sections** - Show/hide content with `{{if condition}}...{{endif}}`
- **Dynamic Tables** - Auto-generate table rows from list data
- **Hierarchical Tables** - Create nested table structures with `{{#list}}...{{/list}}` blocks
- **Repeating Sections** - Repeat paragraphs and tables once per list item with `{{#list}}...{{/list}}` in the document body
- **Markdown Insertion** - Render Markdown (headings, lists, tables, code blocks) as Word content with `{{markdown key}}`
- **Image Replacement** - Replace placeholder images with dynamic content
- **Case-Insensitive Matching** - `{{Name}}`, `{{name}}`, and `{{NAME}}` all match the same data key
- **Formatting Preservation** - Maintains Word formatting (bold, italic, fonts, colors, table borders)
- **Document Properties** - Replace placeholders in title, author, company metadata
- **Headers & Footers** - Process placeholders in headers, footers, footnotes, and endnotes
- **Comprehensive Validation** - Reports all missing placeholders and errors for easy debugging

## Quick Start

Create a Word template with placeholders:

```
Dear {{customer.name}},

Your order total is {{total}}.
```

Generate a document in Elixir:

```elixir
data = %{
  "customer" => %{"name" => "John Doe"},
  "total" => "$99.99"
}

Ootempl.render("template.docx", data, "output.docx")
#=> :ok
```

## Installation

If [available in Hex](https://hex.pm/docs/publish), the package can be installed
by adding `ootempl` to your list of dependencies in `mix.exs`:

```elixir
def deps do
  [
    {:ootempl, "~> 0.5.0"}
  ]
end
```

## Table Templates

### Simple Tables

Table rows are automatically duplicated for list data:

```elixir
data = %{
  "items" => [
    %{"name" => "Widget", "price" => "$10"},
    %{"name" => "Gadget", "price" => "$25"}
  ]
}
```

Template:
```
| Item           | Price           |
| {{items.name}} | {{items.price}} |
```

Output:
```
| Item   | Price |
| Widget | $10   |
| Gadget | $25   |
```

### Hierarchical Tables

For nested data with parent-child relationships, use block markers in dedicated rows:

```elixir
data = %{
  "categories" => [
    %{
      "name" => "Electronics",
      "subtotal" => "$300",
      "items" => [
        %{"desc" => "Phone", "price" => "$200"},
        %{"desc" => "Charger", "price" => "$100"}
      ]
    }
  ]
}
```

Template (marker rows are removed from output):
```
| {{#categories}} |           |         |  <- Marker row (removed)
| {{name}}        |           | {{subtotal}} |  <- Header row
| {{#items}}      |           |         |  <- Marker row (removed)
|                 | {{desc}}  | {{price}} |  <- Body row (repeated)
| {{/items}}      |           |         |  <- Marker row (removed)
| {{/categories}} |           |         |  <- Marker row (removed)
```

Output:
```
| Electronics |         | $300 |
|             | Phone   | $200 |
|             | Charger | $100 |
```

Block markers support:
- **Nested iteration** - Parent/child data hierarchies
- **Data inheritance** - Child rows access both parent and child fields
- **Empty handling** - Empty lists produce no rows

## Repeating Sections

Put `{{#list}}` and `{{/list}}` in paragraphs of their own in the document body
(or a header or footer) to repeat everything between them, paragraphs and
tables alike, once per item:

```
{{#groups}}
{{name}}                                   <- a heading, for example
| Field             | Type             |   <- an ordinary table, its rows
| {{fields.name}}   | {{fields.type}}  |      repeating over each group's fields
{{/groups}}
```

```elixir
data = %{
  "groups" => [
    %{"name" => "Billing Provider", "fields" => [%{"name" => "npi", "type" => "string"}]},
    %{"name" => "Patient", "fields" => [%{"name" => "dateOfBirth", "type" => "string"}]}
  ]
}
```

Each copy is rendered with the item's fields layered over the enclosing data,
so it can use both (`{{name}}` and, say, `{{client.name}}`). Sections nest,
conditionals inside a copy see the item's data, the list key may be a dotted
path (`{{#report.groups}}`), and an empty or `nil` list removes the section.
Inside tables, block markers keep their row-level meaning (see Hierarchical
Tables).

## Markdown Insertion

A paragraph holding only `{{markdown key}}` is replaced by the Markdown in
`key`, rendered as Word content: headings, paragraphs with bold, italic,
strikethrough, inline code and links, nested ordered and unordered lists,
code blocks, tables, block quotes and horizontal rules.

```elixir
Ootempl.render("template.docx", %{"guide" => File.read!("guide.md")}, "out.docx",
  markdown: [
    heading_1: "Heading2",          # map Markdown levels to the template's styles
    table_header_fill: "0B2A4A",
    table_header_color: "FFFFFF",
    code_size: 17,                  # half-points
    spacing_after: 120              # twentieths of a point
  ]
)
```

See `Ootempl.Markdown` for every option. Rendered Markdown is never read as
placeholders, so it may contain `{{` freely.

## Documentation

Documentation can be generated with [ExDoc](https://github.com/elixir-lang/ex_doc)
and published on [HexDocs](https://hexdocs.pm). Once published, the docs can
be found at <https://hexdocs.pm/ootempl>.

