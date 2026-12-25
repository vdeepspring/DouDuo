#!/usr/bin/env python3
"""Compile the real DYConversationReadMarks: a read conversation stays read until a newer message arrives."""
from source_files import read_source
from pathlib import Path
import os, subprocess
root = Path(__file__).resolve().parents[1]
s = read_source(root/'DouDuo/DouyinMessages.swift')
a = s.index('struct DYConversationReadMarks {'); b = s.index('\nstruct DYConversationRow:', a)
code = 'import Foundation\n' + s[a:b] + r'''
var m = DYConversationReadMarks()
precondition(!m.covers("c1", lastMessageID: "100"))
m.mark("c1", lastMessageID: "100")
precondition(m.covers("c1", lastMessageID: "100"))
precondition(m.covers("c1", lastMessageID: "99"))
precondition(!m.covers("c1", lastMessageID: "101"))
precondition(!m.covers("c2", lastMessageID: "100"))
m.mark("c1", lastMessageID: "90")
precondition(!m.covers("c1", lastMessageID: "101") && m.covers("c1", lastMessageID: "100"))
m.mark("c1", lastMessageID: "101")
precondition(m.covers("c1", lastMessageID: "101"))
m.mark("c3", lastMessageID: nil)
precondition(m.covers("c3", lastMessageID: nil) && !m.covers("c3", lastMessageID: "5"))
print("PASS conversation read marks: cover older/equal, newer message reopens unread, per-conversation, no rollback")
'''
p = Path(os.environ.get('TMPDIR', '/tmp'))/'conversation-read-marks.swift'
p.write_text(code)
subprocess.run(['swift', str(p)], check=True)
