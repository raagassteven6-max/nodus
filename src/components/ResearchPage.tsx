import { useEffect, useState, type FormEvent } from "react";
import { Link } from "react-router-dom";
import { ArrowDownToLine, BookOpen, Check, Clipboard, LoaderCircle, Sparkles } from "lucide-react";
import { backend, listWorkspaces, type ResearchResult, type Workspace } from "../lib/backend";
import { MessageMarkdown } from "./MessageMarkdown";
import { formatModelDisplayName } from "../lib/model-label";

export function ResearchPage() {
  const [instruction, setInstruction] = useState("");
  const [modelCatalog, setModelCatalog] = useState<Array<{id:string;provider:string;name?:string;costClass?:string;price?:string;tasks:string[]}>>([]);
  const [provider, setProvider] = useState(() => localStorage.getItem("nodus.researchProvider") || "google");
  const [modelId, setModelId] = useState(() => localStorage.getItem("nodus.researchModel") || "");
  const [groqAccountId, setGroqAccountId] = useState<"GQ-KEY1" | "GQ-KEY2" | "GQ-KEY3">(() => {
    const saved = localStorage.getItem("nodus.researchGroqAccount");
    return saved === "GQ-KEY2" || saved === "GQ-KEY3" ? saved : "GQ-KEY1";
  });
  const [scope, setScope] = useState<"vault" | "workspace">("vault");
  const [workspaceId, setWorkspaceId] = useState("");
  const [workspaces, setWorkspaces] = useState<Workspace[]>([]);
  const [workspaceError, setWorkspaceError] = useState("");
  const [format, setFormat] = useState<"analytical_report" | "briefing" | "timeline" | "comparison" | "dossier">("analytical_report");
  const [length, setLength] = useState<"concise" | "standard" | "long">("standard");
  const [audience, setAudience] = useState("");
  const [tone, setTone] = useState("");
  const [includeSuggestions, setIncludeSuggestions] = useState(false);
  const [result, setResult] = useState<ResearchResult | null>(null);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState("");
  const [notice, setNotice] = useState("");

  useEffect(() => {
    let active = true;
    backend.models().then(({ models }) => {
      if (!active) return;
      const researchModels = models.filter(model => model.tasks.includes("research"));
      setModelCatalog(researchModels);
      const savedProvider = localStorage.getItem("nodus.researchProvider") || "google";
      const savedModel = localStorage.getItem("nodus.researchModel") || "";
      const savedIsValid = researchModels.some(model => model.id === savedModel && model.provider === savedProvider);
      const availableProvider = researchModels.some(model => model.provider === savedProvider) ? savedProvider : researchModels[0]?.provider || "google";
      const selectedModel = savedIsValid ? savedModel : researchModels.find(model => model.provider === availableProvider)?.id || "";
      setProvider(availableProvider);
      setModelId(selectedModel);
      localStorage.setItem("nodus.researchProvider", availableProvider);
      if (selectedModel) localStorage.setItem("nodus.researchModel", selectedModel);
    }).catch(() => { if (active) setModelCatalog([]); });
    listWorkspaces().then(items => {
      if (!active) return;
      setWorkspaces(items);
      setWorkspaceId(current => current || items[0]?.id || "");
    }).catch(e => {
      if (active) setWorkspaceError(e instanceof Error ? e.message : "Could not load Workspaces.");
    });
    return () => { active = false; };
  }, []);

  async function run(e: FormEvent) {
    e.preventDefault();
    if (busy || !instruction.trim()) return;
    if (!modelId || !modelCatalog.some(model => model.id === modelId && model.provider === provider)) {
      setError("Choose an available provider and model before starting research.");
      return;
    }
    if (scope === "workspace" && !workspaceId) {
      setError("Choose a Workspace before starting this research task.");
      return;
    }
    setBusy(true);
    setError("");
    setNotice("");
    setResult(null);
    try {
      const response = await backend.runResearch({
        instruction: instruction.trim(),
        modelId,
        ...(provider === "groq" ? { groqAccountId } : {}),
        scope,
        workspaceId: scope === "workspace" ? workspaceId : null,
        format,
        length,
        audience: audience.trim() || undefined,
        tone: tone.trim() || undefined,
        includeSuggestions,
      });
      setResult(response);
    } catch (e) {
      setError(e instanceof Error ? e.message : "Research could not be completed.");
    } finally {
      setBusy(false);
    }
  }

  const reportWithSources = () => {
    if (!result) return "";
    const ledger = result.sources.map(source =>
      `[${source.citation}] ${source.documentTitle} · page ${source.pageStart ?? "n/a"} · ${source.headingPath ?? "No heading"} · chunk ${source.chunkId}`
    ).join("\n");
    return `${result.report}\n\n---\n\n## Verified source ledger\n\n${ledger || "No source passages were retrieved."}`;
  };

  async function copyReport() {
    if (!result) return;
    try {
      await navigator.clipboard.writeText(reportWithSources());
      setNotice("Research report and source ledger copied.");
    } catch {
      setNotice("Clipboard access is unavailable in this browser. Select and copy the report instead.");
    }
  }

  function exportReport() {
    if (!result) return;
    const blob = new Blob([reportWithSources()], { type: "text/markdown;charset=utf-8" });
    const url = URL.createObjectURL(blob);
    const anchor = document.createElement("a");
    anchor.href = url;
    anchor.download = `nodus-research-${new Date().toISOString().slice(0, 10)}.md`;
    anchor.click();
    URL.revokeObjectURL(url);
    setNotice("Markdown export prepared.");
  }

  return (
    <>
      <div className="page-heading research-heading">
        <div>
          <div className="eyebrow">INSTRUCTION-DRIVEN INVESTIGATION</div>
          <h1>Research</h1>
          <p>Set a research question, choose the exact provider and model, and define which knowledge Nodus may examine.</p>
        </div>
        <div className="research-mark"><BookOpen size={19}/><span>MANUAL PROVIDER · MODEL SELECTION</span></div>
      </div>

      <form className="research-form detail-panel" onSubmit={run}>
        <label className="workspace-field research-instruction">
          <span>Your research instruction</span>
          <textarea
            value={instruction}
            onChange={e => setInstruction(e.target.value)}
            maxLength={12000}
            rows={7}
            placeholder="Investigate this subject across my sources. Explain what the evidence establishes, connect relevant details, and identify what remains uncertain…"
            required
          />
          <small>Be specific about the question, purpose, and what a useful result should cover. {instruction.length.toLocaleString()} / 12,000</small>
        </label>

        <div className="research-controls">
          <label className="workspace-field">
            <span>Provider</span>
            <select value={provider} onChange={e => {
              const next = e.target.value;
              const nextModel = modelCatalog.find(model => model.provider === next)?.id || "";
              setProvider(next);
              setModelId(nextModel);
              localStorage.setItem("nodus.researchProvider", next);
              if (nextModel) localStorage.setItem("nodus.researchModel", nextModel);
            }}>
              {[...new Set(modelCatalog.map(model => model.provider))].map(value => (
                <option key={value} value={value}>
                  {value === "google" ? "Google · Free tier" : value === "groq" ? "Groq · Free tier" : "AWS Bedrock · Credit-backed"}
                </option>
              ))}
            </select>
            <small>Choose the provider that will run this investigation.</small>
          </label>
          {provider === "groq" && (
            <label className="workspace-field groq-account-field">
              <span>Groq API Account</span>
              <select value={groqAccountId} onChange={e => {
                setGroqAccountId(e.target.value as "GQ-KEY1" | "GQ-KEY2" | "GQ-KEY3");
                localStorage.setItem("nodus.researchGroqAccount", e.target.value);
              }}>
                <option value="GQ-KEY1">GQ-KEY1 — Original Key</option>
                <option value="GQ-KEY2">GQ-KEY2 — Second Account</option>
                <option value="GQ-KEY3">GQ-KEY3 — Third Account</option>
              </select>
              <small>Choose the API account independently of the Groq model. Only this account is used; no rotation or provider fallback.</small>
            </label>
          )}
          <label className="workspace-field">
            <span>Model</span>
            <select value={modelId} onChange={e => {
              setModelId(e.target.value);
              localStorage.setItem("nodus.researchModel", e.target.value);
            }} disabled={!modelCatalog.some(model => model.provider === provider)}>
              {modelCatalog.filter(model => model.provider === provider).map(model => (
                <option key={model.id} value={model.id}>
                  {formatModelDisplayName(model.id, model.name)}{model.costClass === "credit_backed" ? " · AWS-Billed" : " · Free Tier"}
                </option>
              ))}
            </select>
            <small>{modelCatalog.find(model => model.id === modelId)?.price || "Select a model available for Research."}</small>
          </label>
          <label className="workspace-field">
            <span>Knowledge scope</span>
            <select value={scope} onChange={e => setScope(e.target.value as "vault" | "workspace")}>
              <option value="vault">Entire Vault</option>
              <option value="workspace">One Workspace</option>
            </select>
            <small>Limit retrieval to your Vault or a single Workspace.</small>
          </label>
          {scope === "workspace" && (
            <label className="workspace-field">
              <span>Workspace</span>
              <select value={workspaceId} onChange={e => setWorkspaceId(e.target.value)} disabled={!workspaces.length}>
                <option value="">{workspaces.length ? "Choose a Workspace" : "No Workspaces available"}</option>
                {workspaces.map(space => <option key={space.id} value={space.id}>{space.name}</option>)}
              </select>
              {workspaceError && <small>{workspaceError}</small>}
            </label>
          )}
          <label className="workspace-field">
            <span>Output format</span>
            <select value={format} onChange={e => setFormat(e.target.value as typeof format)}>
              <option value="analytical_report">Analytical report</option>
              <option value="briefing">Briefing</option>
              <option value="timeline">Timeline</option>
              <option value="comparison">Comparison</option>
              <option value="dossier">Dossier</option>
            </select>
            <small>Choose the structure best suited to the investigation.</small>
          </label>
          <label className="workspace-field">
            <span>Depth</span>
            <select value={length} onChange={e => setLength(e.target.value as typeof length)}>
              <option value="concise">Concise</option>
              <option value="standard">Standard</option>
              <option value="long">Long</option>
            </select>
            <small>Set how much detail the report should contain.</small>
          </label>
        </div>

        <div className="research-controls research-optional">
          <label className="workspace-field">
            <span>Audience <small>Optional</small></span>
            <input value={audience} onChange={e => setAudience(e.target.value)} maxLength={120} placeholder="e.g. technical reader, general audience"/>
          </label>
          <label className="workspace-field">
            <span>Tone <small>Optional</small></span>
            <input value={tone} onChange={e => setTone(e.target.value)} maxLength={120} placeholder="e.g. direct, academic, editorial"/>
          </label>
          <label className="research-checkbox">
            <input type="checkbox" checked={includeSuggestions} onChange={e => setIncludeSuggestions(e.target.checked)}/>
            <span><b>Include research leads</b><small>Suggest follow-up questions separately from findings.</small></span>
          </label>
        </div>

        <div className="research-submit-row">
          <p>Nodus uses only the provider and model you select—there is no automatic routing or fallback. Google and Groq use their configured free-tier routes. AWS Bedrock is billable; eligible AWS credits may offset charges, and any uncovered usage is billed to your AWS account.</p>
          <button className="primary-btn" type="submit" disabled={busy || !instruction.trim() || !modelId || (scope === "workspace" && !workspaceId)}>
            {busy ? <><LoaderCircle className="spin" size={15}/> Researching…</> : <><Sparkles size={15}/> Start research</>}
          </button>
        </div>
      </form>

      {error && <div className="inline-alert research-alert">{error}</div>}
      {notice && <div className="research-notice"><Check size={14}/>{notice}</div>}
      {busy && <div className="research-progress"><LoaderCircle className="spin" size={18}/><div><b>Working through your sources</b><small>Retrieving relevant passages, checking approved knowledge, and drafting the report.</small></div></div>}

      {result && (
        <section className="research-result">
          <div className="research-result-head">
            <div><div className="eyebrow">RESEARCH OUTPUT</div><h2>Your report</h2><p>{result.provider} · {result.model} · {result.costClass.replaceAll("_", " ")} · {result.sources.length} cited passages · {result.rilContextCount} approved RIL records</p></div>
            <div className="research-actions">
              <button className="quiet-btn" type="button" onClick={copyReport}><Clipboard size={14}/> Copy</button>
              <button className="quiet-btn" type="button" onClick={exportReport}><ArrowDownToLine size={14}/> Export .md</button>
            </div>
          </div>
          {result.partial && <div className="inline-alert research-alert">The provider reached its output limit. This report is partial; do not treat it as a complete investigation.</div>}
          {result.warnings.length > 0 && <div className="research-warnings">{result.warnings.map(w => <span key={w}>{w.replaceAll("_", " ")}</span>)}</div>}
          <article className="research-report detail-panel"><MessageMarkdown content={result.report}/></article>
          <div className="research-ledger">
            <div className="section-head"><div><h2>Source ledger</h2><p>Only these verified passages can be cited as Nodus source evidence.</p></div><span>{result.sources.length} sources</span></div>
            {result.sources.length ? result.sources.map(source => (
              <Link className="research-source" key={source.citation + source.chunkId} to={`/vault/${source.documentId}`}>
                <span className="research-citation">[{source.citation}]</span>
                <span className="research-source-copy"><b>{source.documentTitle}</b><small>{source.pageStart ? `Page ${source.pageStart}${source.pageEnd && source.pageEnd !== source.pageStart ? `–${source.pageEnd}` : ""}` : "Page not recorded"}{source.headingPath ? ` · ${source.headingPath}` : ""} · {source.sourceType.replaceAll("_", " ")}</small></span>
                <small>Open source ↗</small>
              </Link>
            )) : <div className="empty-state">No source passages were retrieved in this scope. Any general context in the report is labeled separately.</div>}
          </div>
          <p className="muted-note">This report is temporary output. It has not been saved as a Research artifact or promoted into approved knowledge. Review its evidence before reusing any conclusion.</p>
        </section>
      )}
    </>
  );
}
