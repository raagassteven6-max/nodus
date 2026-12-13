import ReactMarkdown, { type Components } from "react-markdown";
import remarkGfm from "remark-gfm";
import type { Root } from "hast";

/**
 * Convert plain citation markers into superscripts after Markdown parsing.
 * This deliberately skips inline/fenced code so examples remain literal.
 */
function rehypeCitationMarks() {
  return (tree: Root) => {
    const walk = (node: any, inCode = false) => {
      const isCode = node.type === "element" && (node.tagName === "code" || node.tagName === "pre");
      const codeContext = inCode || isCode;
      if (!("children" in node) || !Array.isArray(node.children)) return;
      const next: any[] = [];
      for (const child of node.children) {
        if (child.type === "text" && !codeContext) {
          const parts = child.value.split(/(\[\d+(?:\s*,\s*\d+)*\])/g);
          for (const part of parts) {
            if (!part) continue;
            if (/^\[\d+(?:\s*,\s*\d+)*\]$/.test(part)) {
              next.push({ type: "element", tagName: "sup", properties: { className: ["citation-mark"] }, children: [{ type: "text", value: part }] });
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
  a: ({ children, node: _node, ...props }) => <a {...props} target="_blank" rel="noopener noreferrer">{children}</a>,
  table: ({ children, node: _node, ...props }) => <div className="markdown-table-wrap"><table {...props}>{children}</table></div>,
  pre: ({ children, node: _node, ...props }) => <pre className="markdown-code-block" {...props}>{children}</pre>,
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
