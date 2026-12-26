// A small terminal: enough of VT100 for a boot log and a shell prompt.
// Copyright the Wattstone authors. Apache License 2.0.
(function (root) {
'use strict';
class Terminal {
  constructor(element, reply) {
    this.element = element; this.reply = reply;
    this.decoder = new TextDecoder();
    this.clear();
  }
  clear() { this.lines = ['']; this.row = 0; this.col = 0; this.escape = null; this.render(); }
  get text() { return this.lines.join('\n'); }
  line() { while (this.lines.length <= this.row) this.lines.push(''); return this.lines[this.row]; }
  put(ch) {
    let line = this.line();
    if (line.length < this.col) line += ' '.repeat(this.col - line.length);
    this.lines[this.row] = line.slice(0, this.col) + ch + line.slice(this.col + 1);
    this.col++;
  }
  write(bytes) {
    for (const ch of this.decoder.decode(bytes, { stream: true })) {
      if (this.escape !== null) this.sequence(ch);
      else if (ch === '\x1b') this.escape = '';
      else if (ch === '\n') { this.row++; this.col = 0; this.line(); }
      else if (ch === '\r') this.col = 0;
      else if (ch === '\b') this.col = Math.max(0, this.col - 1);
      else if (ch === '\t') do this.put(' '); while (this.col % 8);
      else if (ch >= ' ') this.put(ch);
    }
    if (this.lines.length > 3000) {
      const drop = this.lines.length - 3000;
      this.lines.splice(0, drop); this.row = Math.max(0, this.row - drop);
    }
    this.render();
  }
  sequence(ch) {
    if (this.escape === '' && ch !== '[') { this.escape = null; return; }
    if (this.escape === '' || /[\d;?]/.test(ch)) { this.escape += ch; return; }
    const n = parseInt(this.escape.slice(1), 10) || 0;
    this.escape = null;
    if (ch === 'K') this.lines[this.row] = n === 2 ? '' : this.line().slice(0, this.col);
    else if (ch === 'J' && n === 2) { this.lines = ['']; this.row = 0; this.col = 0; }
    else if (ch === 'J') { this.lines.length = this.row + 1; this.lines[this.row] = this.line().slice(0, this.col); }
    else if (ch === 'C') this.col += n || 1;
    else if (ch === 'D') this.col = Math.max(0, this.col - (n || 1));
    else if (ch === 'n' && n === 6) this.reply(`\x1b[${Math.min(this.row + 1, 24)};${this.col + 1}R`);
  }
  render() {
    if (this.pending) return;
    this.pending = true;
    requestAnimationFrame(() => {
      this.pending = false;
      const box = this.element, pinned = box.scrollHeight - box.scrollTop - box.clientHeight < 40;
      const line = this.line();
      const before = this.lines.slice(0, this.row).join('\n') + (this.row ? '\n' : '');
      const cursor = document.createElement('span');
      cursor.className = 'cursor';
      cursor.textContent = line[this.col] || ' ';
      const after = line.slice(this.col + 1) + this.lines.slice(this.row + 1).map((l) => '\n' + l).join('');
      box.replaceChildren(before + line.slice(0, this.col).padEnd(this.col), cursor, after);
      if (pinned) box.scrollTop = box.scrollHeight;
    });
  }
}
root.Terminal = Terminal;
})(self);
