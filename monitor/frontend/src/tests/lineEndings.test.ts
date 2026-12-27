import { describe, expect, it } from 'vitest'
import { readText, writeText } from '../lib/lineEndings'

describe('a file in the editor and back', () => {
  const kept = ['', 'one', 'one\n', 'one\r\ntwo\r\n', '#!/bin/sh\necho a\r\necho b\n', 'a\rb\r', '\uFEFFWrite-Host é\r\n']

  it.each(kept)('is the same when nothing was typed: %j', (raw) => {
    const file = readText(raw)
    expect(file.text).not.toMatch(/[\r\uFEFF]/)
    expect(writeText(file.text, file)).toBe(raw)
  })

  it('keeps the ending of every line but the edited ones', () => {
    const file = readText('#!/bin/sh\na\r\nb\nc\nd\r\n')
    expect(writeText('#!/bin/sh\na\nB\nnew\nc\nd\n', file)).toBe('#!/bin/sh\na\r\nB\nnew\nc\nd\r\n')
    expect(writeText('#!/bin/sh\nd\n', file)).toBe('#!/bin/sh\nd\r\n')
  })

  it('gives new lines the usual ending of the file', () => {
    expect(writeText('one\nand\ntwo\n', readText('one\r\ntwo\r\n'))).toBe('one\r\nand\r\ntwo\r\n')
    expect(writeText('one\ntwo', readText('one'))).toBe('one\ntwo')
  })
})
