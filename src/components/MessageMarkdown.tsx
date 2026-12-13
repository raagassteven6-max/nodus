import ReactMarkdown, { type Components } from "react-markdown";
import remarkGfm from "remark-gfm";
import type { Element, Root } from "hast";

/**
 * Convert plain citation markers into superscripts after Markdown parsing.
 * This deliberately skips inline/fenced code so examples remain literal.
 */
function rehypeCitationMarks() {
  return (tree: Root) => {
    const walk = (node: Element | Root, inCode = false) => {
      const isCode = node.type === "element" && (node.tagName === "code" || node.tagName === "pre");
      const codeContext = inCode || isCode;
      if (!("children" in node) || !Array.isArray(node.children)) return;
      const next: typeof node.children = [];
      for (const child of node.children) {
        if (child.type === "text" && !codeContext) {
          const parts = child.value.split(/(\\[\\d+(?:\\s*,\\s*\\d+)*\\])/g);
          for (const part of parts) {
            if (!part) continue;
            if (/^\\[\\d+(?:\\s*,\\s*\\d+)*\\]$/.test(part)) {
              next.push({ type: "element", tagName: "sup", properties: { className: ["citation-mark"] }, children: [{ type: "text", value: part }] } as Element);
            } else {
              next.push({ type: "text", value: part });
            }
          }
        } else {
          if (child.type === "element") walk(child, codeContext);
          next.push(child);
        }
      }
      node.children = next;
    };
    walk(tree);
  };
}

const components: Components = {
  a: ({ children, ...props }) => <a {...props} target="_blank" rel="noopener noreferrer">{children}</a>,
  table: ({ children, ...props }) => <div className="markdown-table-wrap"><table {...props}>{children}</table></div>,
  pre: ({ children, ...props }) => <pre className="markdown-code-block" {...props}>{children}</pre>,
};

export function MessageMarkdown({ content }: { content: string }) {
  return (
    <div className="message-content markdown-body">
      <ReactMarkdown remarkPlugins={[remarkGfm]} rehypePlugins={[rehypeCitationMarks]} components={components}>
        {content}
      </ReactMarkdown>
    </div>
  );
}
