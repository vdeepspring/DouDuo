#!/usr/bin/env python3
"""Compile the production, Foundation-only navigation state without UIKit/network."""
import os, pathlib, subprocess, tempfile
root = pathlib.Path(__file__).resolve().parents[1]
source = root / 'DouDuo/DYMessageNavigation.swift'
assert source.exists(), 'RED: unified message detail navigation is not implemented'
swift = '''
@main struct NavigationTests {
 static func main() {
  var n = DYMessageNavigation()
  precondition(!n.isChat && n.path.isEmpty)
  n.show(.strangers)
  n.openChat("someone")
  precondition(n.isChat && n.path == [.strangers]) // 聊天盖在左栏上，左栏位置不丢
  n.openChat("friend")
  precondition(n.chatID == "friend")
  n.closeChat()
  precondition(!n.isChat && n.path == [.strangers]) // 先关聊天，再退左栏
  n.show(.notices)
  precondition(n.path == [.notices])
  n.path = []
  precondition(n == DYMessageNavigation())
  print("PASS navigation: chat over list, layered back, page switching")
 }
}
'''
with tempfile.TemporaryDirectory(prefix='message-navigation-', dir=os.environ['TMPDIR']) as d:
    p=pathlib.Path(d); (p/'Tests.swift').write_text(swift)
    subprocess.run(['swiftc', str(source), str(p/'Tests.swift'), '-o', str(p/'tests')],check=True)
    subprocess.run([str(p/'tests')],check=True)
