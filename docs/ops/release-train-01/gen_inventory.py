"""Generates the verifiable annex: every open PR, its head, and whether that head is already an ancestor of the production commit.
Usage (from a clone): gh pr list --state open --limit 100 --json number,headRefOid,isDraft,baseRefName,updatedAt | python3 gen_inventory.py <prod_sha>"""
import json, subprocess, sys

prod = sys.argv[1]
git = lambda *a: subprocess.run(['git', *a], capture_output=True, text=True)
rows = sorted(json.load(sys.stdin), key=lambda p: -p['number'])
inside, outside = [], []
for p in rows:
    head = p['headRefOid']
    if git('merge-base', '--is-ancestor', head, prod).returncode == 0:
        inside.append(f"#{p['number']} `{head[:8]}`")
    else:
        new = sum(1 for l in git('cherry', prod, head).stdout.split('\n') if l.startswith('+ '))
        outside.append(f"| #{p['number']} | `{head[:8]}` | {p['updatedAt'][:10]} | {'sí' if p['isDraft'] else 'no'} | {new} |")
print(f"PR abiertos: {len(rows)}. Cabeza ya contenida en producción: {len(inside)}. No contenida: {len(outside)}.\n")
print('### Cabeza contenida en producción (abiertos, pero su código ya está desplegado)\n')
print(', '.join(inside) + '\n')
print('### Cabeza no contenida en producción\n')
print('La columna «commits sin equivalente» usa `git cherry`: 0 significa que sus parches ya están en producción.\n')
print('| PR | Cabeza | Actualizado | Borrador | Commits sin equivalente |')
print('|---|---|---|---|---|')
print('\n'.join(outside))
