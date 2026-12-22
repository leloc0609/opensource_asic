"""Copy a Liberty file without the cells matching the given exclusion lists
(LibreLane's no_synth.cells and drc_exclude.cells), for restructure's ABC."""
import sys, fnmatch, re
lib, out, keepf, *lists = sys.argv[1:]
keep = set(open(keepf).read().split())  # cells already in the design: ABC must know them
pats = [l.strip() for f in lists for l in open(f) if l.strip() and not l.startswith('#')]
s = open(lib).read()
res, i, dropped = [], 0, 0
for m in re.finditer(r'\n\s*cell\s*\(\s*"?([\w]+)"?\s*\)\s*\{', s):
    if m.start() < i: continue
    name = m.group(1)
    # find the matching close brace
    depth, j = 0, m.end() - 1
    while True:
        c = s[j]
        if c == '{': depth += 1
        elif c == '}':
            depth -= 1
            if depth == 0: break
        j += 1
    if name not in keep and any(fnmatch.fnmatch(name, p) for p in pats):
        res.append(s[i:m.start()]); i = j + 1; dropped += 1
res.append(s[i:])
open(out, 'w').write(''.join(res))
print(f"dropped {dropped} cells")
