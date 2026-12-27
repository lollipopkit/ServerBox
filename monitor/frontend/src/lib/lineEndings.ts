/// A text file as a `<textarea>` holds it, and back.
///
/// The field has `\n` for every line ending and no byte order mark, whatever
/// the file has. Both are the file's, and nobody edited them: a script that
/// Windows PowerShell reads by its mark, or a file with a few `\r\n` among its
/// lines, has to come back from a save as it was but for what was typed.

const BOM = '\uFEFF'

export interface FileText {
  /// What the field shows.
  text: string
  bom: boolean
  lines: string[]
  /// The ending after each line but the last.
  ends: string[]
}

export function readText(raw: string): FileText {
  const bom = raw.startsWith(BOM)
  const body = bom ? raw.slice(BOM.length) : raw
  const lines: string[] = []
  const ends: string[] = []
  let from = 0
  for (const m of body.matchAll(/\r\n|\n|\r/g)) {
    lines.push(body.slice(from, m.index))
    ends.push(m[0])
    from = m.index + m[0].length
  }
  lines.push(body.slice(from))
  return { text: lines.join('\n'), bom, lines, ends }
}

/// [text], edited from [was], as the file is to hold it: a line before or after
/// the edited part has the ending it had, and one in it the file's usual one.
export function writeText(text: string, was: FileText): string {
  const lines = text.split('\n')
  const usual = usualEnd(was.ends)
  const most = Math.min(lines.length, was.lines.length)
  let head = 0
  while (head < most && lines[head] === was.lines[head]) head++
  let tail = 0
  while (tail < most - head && lines[lines.length - 1 - tail] === was.lines[was.lines.length - 1 - tail]) tail++
  let out = was.bom ? BOM : ''
  lines.forEach((line, i) => {
    out += line
    if (i === lines.length - 1) return
    const old = i < head ? i : i >= lines.length - tail ? i + was.lines.length - lines.length : -1
    out += was.ends[old] ?? usual
  })
  return out
}

/// The most frequent one; `\n` for a file of one line.
function usualEnd(ends: string[]): string {
  let best = '\n'
  let most = 0
  for (const end of ['\n', '\r\n', '\r']) {
    const n = ends.reduce((sum, e) => sum + Number(e === end), 0)
    if (n > most) [best, most] = [end, n]
  }
  return best
}
