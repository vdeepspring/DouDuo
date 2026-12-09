#!/usr/bin/env python3
"""Fit 画面在竖屏直板机上偏上摆放；铺满、横屏窗口、Duo 不偏移。"""
from pathlib import Path
import re, os, subprocess
root = Path(__file__).resolve().parents[1]
s = (root / 'DouDuo/DYVideoFit.swift').read_text()
ratio = re.search(r'    static let fitTopGapRatio: CGFloat = [0-9.]+', s).group()
f = re.search(r'    static func fitVerticalBias\(.*?\n    }', s, re.S).group()
code = 'import Foundation\nimport CoreGraphics\nenum M {\n' + ratio + '\n' + f + '\n}\n' + '''
let phone = CGSize(width: 440, height: 956)
let wide = CGSize(width: 440, height: 440 * 9 / 16)
let b = M.fitVerticalBias(viewport: phone, fitted: wide, isDuo: false)
precondition(b < 0, "横屏视频应偏上")
let top = (phone.height - wide.height) / 2 + b
precondition(top < (phone.height - wide.height) / 2 && top > 0)
precondition(M.fitVerticalBias(viewport: phone, fitted: phone, isDuo: false) == 0)
precondition(M.fitVerticalBias(viewport: phone, fitted: wide, isDuo: true) == 0)
precondition(M.fitVerticalBias(viewport: CGSize(width: 900, height: 440), fitted: CGSize(width: 782, height: 440), isDuo: false) == 0)
print("PASS fit vertical bias")
'''
p = Path(os.environ.get('TMPDIR', '/tmp')) / 'fit-vertical-bias.swift'
p.write_text(code)
subprocess.run(['swift', str(p)], check=True)
