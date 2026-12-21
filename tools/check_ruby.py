# -*- coding: utf-8 -*-
"""Ruby 结构静态检查（本机没有 Ruby 解释器时的替代手段）。

不是完整解析器，只做两件事：
  1. 逐文件检查 def / class / module / case / begin / while / until / for / do /
     语句级 if / unless 与 end 的配平；
  2. 检查 () [] {} 配平。

已处理的干扰项：注释、单/双引号字符串、#{} 插值（含嵌套引号）、%w[] %i[]、
方法名 end / class（如 edge.end、error.class）不会被当作关键字。
运行：python tools/check_ruby.py，退出码 0 表示全部通过。
"""
import os
import sys

KEYWORD_OPEN = {'def', 'class', 'module', 'case', 'begin', 'for'}
CONDITIONAL = {'if', 'unless', 'while', 'until'}
MEMBER_PREFIX = {'.', '&.', '::'}


def scan(text):
    """返回 (tokens, brackets)。token = (kind, value, line, first_on_line, outer_code)。"""
    tokens = []
    brackets = []
    modes = ['code']          # code / interp / dq / sq / pct
    interp_depth = [0]
    line = 1
    index = 0
    size = len(text)
    at_line_start = True
    buf = []
    buf_first = True
    buf_outer = True

    def flush():
        nonlocal buf_first
        if not buf:
            return
        word = ''.join(buf)
        del buf[:]
        tokens.append(('word', word, line, buf_first, buf_outer))
        buf_first = False

    while index < size:
        ch = text[index]
        mode = modes[-1]

        if mode in ('code', 'interp'):
            if ch == '\n':
                flush()
                line += 1
                at_line_start = True
                index += 1
                continue
            if ch in ' \t\r':
                flush()
                index += 1
                continue
            if ch == '#':
                flush()
                while index < size and text[index] != '\n':
                    index += 1
                continue
            if ch == '"':
                flush()
                modes.append('dq')
                index += 1
                continue
            if ch == "'":
                flush()
                modes.append('sq')
                index += 1
                continue
            if ch == '%' and index + 1 < size and text[index + 1] in 'wiqQ':
                flush()
                modes.append('pct')
                index += 2
                continue
            if ch.isalnum() or ch == '_':
                if not buf:
                    buf_first = at_line_start
                    buf_outer = (mode == 'code')
                buf.append(ch)
                at_line_start = False
                index += 1
                continue

            flush()
            if mode == 'code' and ch in '([{':
                brackets.append((ch, line))
            elif mode == 'code' and ch in ')]}':
                brackets.append((ch, line))

            if ch == ':' and index + 1 < size and text[index + 1] == ':':
                tokens.append(('punct', '::', line, at_line_start, mode == 'code'))
                at_line_start = False
                index += 2
                continue
            if ch == '&' and index + 1 < size and text[index + 1] == '.':
                tokens.append(('punct', '&.', line, at_line_start, mode == 'code'))
                at_line_start = False
                index += 2
                continue

            tokens.append(('punct', ch, line, at_line_start, mode == 'code'))
            at_line_start = False

            if mode == 'interp':
                if ch == '{':
                    interp_depth[-1] += 1
                elif ch == '}':
                    interp_depth[-1] -= 1
                    if interp_depth[-1] <= 0:
                        modes.pop()
                        interp_depth.pop()
            index += 1
            continue

        if mode == 'dq':
            if ch == '\\':
                index += 2
                continue
            if ch == '#' and index + 1 < size and text[index + 1] == '{':
                modes.append('interp')
                interp_depth.append(1)
                index += 2
                continue
            if ch == '"':
                modes.pop()
            if ch == '\n':
                line += 1
            index += 1
            continue

        if mode == 'sq':
            if ch == '\\':
                index += 2
                continue
            if ch == "'":
                modes.pop()
            if ch == '\n':
                line += 1
            index += 1
            continue

        if mode == 'pct':
            if ch == '\\':
                index += 2
                continue
            if ch == ']':
                modes.pop()
            if ch == '\n':
                line += 1
            index += 1
            continue

        index += 1

    flush()
    return tokens, brackets


def check_file(path):
    with open(path, encoding='utf-8') as handle:
        text = handle.read()
    tokens, brackets = scan(text)

    errors = []
    stack = []
    prev = None

    for kind, value, line, first, outer in tokens:
        if kind == 'punct':
            prev = value
            continue
        if not outer:
            prev = value
            continue

        if value == 'end' and prev not in MEMBER_PREFIX:
            if not stack:
                errors.append('%s:%d 多余的 end' % (path, line))
            else:
                stack.pop()
        elif value in KEYWORD_OPEN:
            stack.append((value, line))
        elif value == 'do':
            stack.append(('do', line))
        elif value in CONDITIONAL and first:
            stack.append((value, line))
        prev = value

    for name, line in stack:
        errors.append('%s:%d %s 缺少对应的 end' % (path, line, name))

    pairs = {')': '(', ']': '[', '}': '{'}
    opens = []
    for ch, line in brackets:
        if ch in '([{':
            opens.append((ch, line))
        else:
            if not opens:
                errors.append('%s:%d 多余的 %s' % (path, line, ch))
                continue
            top, top_line = opens.pop()
            if top != pairs[ch]:
                errors.append('%s:%d %s 与第 %d 行的 %s 不匹配' % (path, line, ch, top_line, top))
    for ch, line in opens:
        errors.append('%s:%d %s 未闭合' % (path, line, ch))

    return errors, len(stack)


def main():
    here = os.path.dirname(os.path.abspath(__file__))
    root = os.path.dirname(here)
    targets = []
    for base, _dirs, files in os.walk(root):
        if os.sep + 'tools' in base:
            continue
        for name in files:
            if name.endswith('.rb'):
                targets.append(os.path.join(base, name))
    targets.sort()

    failed = 0
    for path in targets:
        errors, leftover = check_file(path)
        relative = os.path.relpath(path, root)
        if errors:
            failed += 1
            print('[FAIL] %s (未闭合块 %d)' % (relative, leftover))
            for item in errors:
                print('       ' + item)
        else:
            print('[ OK ] %s' % relative)
    print('')
    print('检查 %d 个文件，%d 个有问题。' % (len(targets), failed))
    return 1 if failed else 0


if __name__ == '__main__':
    sys.exit(main())
