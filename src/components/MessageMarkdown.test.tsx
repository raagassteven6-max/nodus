import { renderToStaticMarkup } from "react-dom/server";
import { describe, expect, it } from "vitest";
import { MessageMarkdown } from "./MessageMarkdown";

describe("MessageMarkdown", () => {
  it("renders common Markdown structures instead of exposing syntax", () => {
    const html = renderToStaticMarkup(
      <MessageMarkdown content={`# Summary

This is **important**, *useful*, and ~~outdated~~.

- First item
- Second item with [1, 2]

1. One
2. Two

> A quoted passage.

| Topic | Status |
| --- | --- |
| Retrieval | Ready |

` + "```ts" + `
const answer: string = "hello";
` + "```"} />
    );

    expect(html).toContain("<h1>");
    expect(html).toContain("<strong>important</strong>");
    expect(html).toContain("<em>useful</em>");
    expect(html).toContain("<del>outdated</del>");
    expect(html).toContain("<ul>");
    expect(html).toContain("<ol>");
    expect(html).toContain("<blockquote>");
    expect(html).toContain("<table>");
    expect(html).toContain("<pre");
    expect(html).toContain("<code");
    expect(html).toContain('class="citation-mark"');
    expect(html).not.toContain("**important**");
  });

  it("does not render embedded raw HTML", () => {
    const html = renderToStaticMarkup(
      <MessageMarkdown content={'<img src=x onerror="alert(1)"> **safe**'} />
    );

    expect(html).not.toContain("<img");
    expect(html).toContain("<strong>safe</strong>");
  });

  it("keeps Markdown-looking text inside code literal", () => {
    const html = renderToStaticMarkup(
      <MessageMarkdown content={"`**not bold** [1]`"} />
    );

    expect(html).toContain("<code>");
    expect(html).toContain("**not bold**");
    expect(html).toContain("[1]");
    expect(html).not.toContain("citation-mark");
  });

  it("renders GFM task lists and safe external links", () => {
    const html = renderToStaticMarkup(
      <MessageMarkdown content={"- [x] Evidence checked\\n- [ ] Follow-up needed\\n\\n[Source](https://example.com)"} />
    );
    expect(html).toContain('type="checkbox"');
    expect(html).toContain('href="https://example.com"');
    expect(html).toContain('rel="noopener noreferrer"');
    expect(html).toContain('target="_blank"');
  });

  it("handles an unfinished streaming fence without breaking the message tree", () => {
    const html = renderToStaticMarkup(
      <MessageMarkdown content={"## Partial answer\\n\\nThe result is **still arriving**.\\n\\n\x60\x60\x60json\\n{\\"status\\":\\"pending\\"}"} />
    );
    expect(html).toContain("<h2>");
    expect(html).toContain("<strong>still arriving</strong>");
    expect(html).toContain("<pre");
    expect(html).toContain("pending");
  });
});
