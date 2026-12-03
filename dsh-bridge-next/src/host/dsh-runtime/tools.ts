import { itemId } from './identity.js'
import { json, record, type Data, type Json } from './types.js'

export function toolContent(name: string, rawArguments: unknown): Data {
  let input: Json = typeof rawArguments === 'string' ? rawArguments : json(rawArguments ?? {})
  if (typeof rawArguments === 'string') {
    try { input = JSON.parse(rawArguments) as Json } catch { /* Preserve incomplete or invalid JSON verbatim. */ }
  }
  const args = record(input)
  const content: Data = { kind: 'tool_call', title: name, toolName: name, input }
  if (name === 'bash' || name === 'pwsh') {
    content.kind = 'command'
    if (typeof args.command === 'string') content.command = args.command
  } else if (name === 'web_search') {
    content.kind = 'web_search'
    if (typeof args.query === 'string') content.query = args.query
  } else if (name === 'ask_user_question' || name === 'exit_plan_mode') {
    content.kind = 'input_request'
    content.readOnly = true
  } else if (name.startsWith('mcp__')) {
    content.kind = 'mcp'
    // The full registration name is authoritative; normalized names may contain hashes.
    content.name = name
  } else {
    const action: Record<string, string> = {
      subagent: 'invoke', subagent_fork: 'spawn', send_message: 'send_input',
      wait_agent: 'wait', interrupt_agent: 'close', list_agents: 'unknown',
    }
    if (action[name]) {
      content.kind = 'agent_call'
      content.action = action[name]!
      // DSH's delegation tools start a continuable child that keeps running in
      // the background (official tools reference: 「Fan out independent tasks
      // in the background」; subagent_fork is the same tool bound to the fork
      // backend). The control tools above manage those children and never hand
      // the turn off. Clients seal the reply that precedes a background
      // hand-off and must not wait for the child (pp 2026-11-18).
      if (name === 'subagent' || name === 'subagent_fork') content.runInBackground = true
      if (typeof args.target === 'string') content.targetIds = [args.target]
    }
  }
  return content
}

export function resultContent(blocks: unknown): { output: string, result: Json } {
  const values = Array.isArray(blocks) ? blocks : []
  const output = values.map(block => {
    const value = record(block)
    if (value.type === 'image') return '[图片暂不支持跨设备预览]'
    return typeof value.text === 'string' ? value.text : ''
  }).filter(Boolean).join('\n')
  return { output, result: json(values) }
}

export function enrichToolResult(content: Data, meta: unknown): Data {
  const result: Data = { ...content }
  if (meta !== undefined) result.dshResultMeta = json(meta)
  if (content.isError === true) return result

  // Native write creates deliberately have empty meta.diffs. The successful
  // result identifies the operation; the call arguments hold the full new file.
  const writeStatus = content.toolName === 'write' && typeof content.output === 'string'
    ? /^<path>[\s\S]*<\/path>\r?\n<type>file<\/type>\r?\n<content>\r?\n(Created|Updated) file\r?\n<\/content>$/.exec(content.output.trim())?.[1]
    : undefined
  const input = record(content.input)
  if (writeStatus === 'Created' && typeof input.file_path === 'string' && input.file_path.trim()
      && typeof input.content === 'string') {
    result.kind = 'file_change'
    result.lineStat = { addedLineCount: lineCount(input.content), removedLineCount: 0 }
    result.changes = [{ path: input.file_path, kind: 'add', diff: diffLines(input.content, '+'),
      addedLineCount: lineCount(input.content), removedLineCount: 0, contextual: false }]
    return result
  }

  const diffs = record(meta).diffs
  if (['write', 'edit', 'str_replace_editor'].includes(String(content.toolName)) &&
      Array.isArray(diffs) && diffs.length && diffs.every(diff => {
        const d = record(diff)
        return typeof d.path === 'string' && (d.oldText === null || typeof d.oldText === 'string') && typeof d.newText === 'string'
      })) {
    result.kind = 'file_change'
    let added = 0
    let removed = 0
    let counted = true
    // Native diffs are contextual excerpts, NOT complete before/after files.
    result.changes = diffs.map(diff => {
      const d = record(diff)
      const oldText = d.oldText as string | null
      const newText = d.newText as string
      const counts = diffLineCounts(oldText, newText)
      if (counts === null) counted = false
      else { added += counts.added; removed += counts.removed }
      // A pure insertion hunk can have oldText=null even in an existing file.
      return { path: d.path as string, kind: writeStatus === 'Updated' ? 'update' : d.oldText === null ? 'add' : 'update',
        diff: [diffLines(oldText, '-'), diffLines(newText, '+')].filter(Boolean).join('\n'),
        ...(counts === null ? {} : { addedLineCount: counts.added, removedLineCount: counts.removed }),
        contextual: true }
    })
    result.lineStat = counted ? { addedLineCount: added, removedLineCount: removed } : { uncounted: true }
  }
  return result
}

function splitLines(text: string | null): string[] {
  if (!text) return []
  // Keep the terminator: git counts a CRLF->LF rewrite and a missing final
  // newline as line changes. `diffLines` below still normalizes for display.
  const lines = text.split('\n')
  if (lines[lines.length - 1] === '') lines.pop()
  return lines
}

function lineCount(text: string): number {
  return splitLines(text).length
}

/// Exact changed-line counts between two contextual excerpts. The excerpts
/// include surrounding context, so prefix counting would report context as
/// edits; the LCS measures only the lines that actually differ. A cell cap
/// keeps a pathological excerpt from stalling the runtime; over the cap the
/// hunk is reported as uncounted instead of guessed.
function diffLineCounts(oldText: string | null, newText: string): { added: number, removed: number } | null {
  const a = splitLines(oldText)
  const b = splitLines(newText)
  let start = 0
  while (start < a.length && start < b.length && a[start] === b[start]) start += 1
  let endA = a.length
  let endB = b.length
  while (endA > start && endB > start && a[endA - 1] === b[endB - 1]) { endA -= 1; endB -= 1 }
  const am = a.slice(start, endA)
  const bm = b.slice(start, endB)
  if (am.length === 0) return { added: bm.length, removed: 0 }
  if (bm.length === 0) return { added: 0, removed: am.length }
  if (am.length * bm.length > 4_000_000) return null
  let prev = new Uint32Array(bm.length + 1)
  let cur = new Uint32Array(bm.length + 1)
  for (let i = 1; i <= am.length; i += 1) {
    for (let j = 1; j <= bm.length; j += 1) {
      cur[j] = am[i - 1] === bm[j - 1] ? prev[j - 1] + 1 : Math.max(prev[j], cur[j - 1])
    }
    const swap = prev
    prev = cur
    cur = swap
    cur.fill(0)
  }
  const lcs = prev[bm.length]
  return { added: bm.length - lcs, removed: am.length - lcs }
}

function diffLines(text: string | null, prefix: '+' | '-'): string {
  if (!text) return ''
  return text.replace(/\r\n/g, '\n').replace(/\n$/, '').split('\n').map(line => `${prefix}${line}`).join('\n')
}

export function parentToolItem(externalId: string, callId: string): string {
  return itemId(externalId, 'tool', callId)
}
