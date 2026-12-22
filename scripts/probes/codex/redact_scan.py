
import re, glob, os, sys
pat = re.compile(r"(sk-[A-Za-z0-9_\-]{12,}|eyJ[A-Za-z0-9_\-]{10,}\.[A-Za-z0-9_\-]{10,}\.[A-Za-z0-9_\-]+|(?i:bearer)\s+[A-Za-z0-9._\-]{12,}|gh[pousr]_[A-Za-z0-9]{20,}|xox[abpr]-[A-Za-z0-9\-]{10,}|AKIA[0-9A-Z]{16})")
d = sys.argv[1]
for f in sorted(glob.glob(os.path.join(d, "*"))):
    s = open(f).read(); n = len(pat.findall(s))
    if n: open(f, "w").write(pat.sub("[REDACTED]", s))
    print(os.path.basename(f), len(s), n)
