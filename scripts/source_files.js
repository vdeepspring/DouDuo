// 同 source_files.py：按原文件名读拆开的大文件，各部分按顺序接起来。
const fs = require('fs'), path = require('path');
const parts = JSON.parse(fs.readFileSync(path.join(__dirname, 'source_parts.json'), 'utf8'));
exports.readSource = file => (parts[path.basename(file)] || [path.basename(file)])
  .map(name => fs.readFileSync(path.join(path.dirname(file), name), 'utf8')).join('\n');
