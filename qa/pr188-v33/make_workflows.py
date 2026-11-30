#!/usr/bin/env python3
"""Derives the two SYNTHETIC rehearsal image workflows from the audited build/pr188-image.yml. Every change is listed here;
`--check` fails if the committed files differ from this derivation (the CI job runs it)."""
import hashlib
import pathlib
import sys

ROOT = pathlib.Path(__file__).resolve().parents[2]
BRANCH = 'qa/pr188-v33-rehearsal-20261130'
AUDITED_SHA256 = '1944fc5a9c6c79bf8d4c313cec4180bad6cc867067afceadef0ae64158c93a56'

SYNTH_STEP = '''    steps:
      - name: Synthetic build key (NOT a secret; masked only to imitate how GitHub masks the real one)
        run: |
          set -euo pipefail
          key="$(python3 -I - <<'PY'
          import base64, hashlib, hmac, json, os
          b = lambda d: base64.urlsafe_b64encode(d).rstrip(b'=').decode()
          secret = hashlib.sha256(('pr188-v33-synthetic-only|' + os.environ['GITHUB_SHA']).encode()).hexdigest()
          body = b(json.dumps({'alg': 'HS256', 'typ': 'JWT'}).encode()) + '.' + b(json.dumps({'role': 'anon', 'iss': 'rblab', 'exp': 4102444800}).encode())
          print(body + '.' + b(hmac.new(secret.encode(), body.encode(), hashlib.sha256).digest()))
          PY
          )"
          echo "::add-mask::$key"
          echo "NEXT_PUBLIC_SUPABASE_ANON_KEY=$key" >> "$GITHUB_ENV"
'''


def swap(text, old, new):
    assert text.count(old) == 1, f'expected exactly one {old!r}'
    return text.replace(old, new)


def derive(audited, name, file, url):
    body = audited[audited.index('name: '):]
    head = ('# SYNTHETIC REHEARSAL of build/pr188-image.yml (derived by qa/pr188-v33/make_workflows.py). Never deploy its artifact.\n'
            '# PUSHING THE BRANCH RUNS IT. No repository secret, no repository variable, no server connection.\n')
    body = swap(body, 'name: WACRM PR188 image (artifact only)', f'name: {name}')
    body = swap(body, "    branches: [qa/pr188-image-20261130]\n    paths: ['.github/workflows/pr188-image.yml']\n", f'    branches: [{BRANCH}]\n')
    body = swap(body, 'group: wacrm-pr188-image', f'group: {file}')
    body = swap(body, '      NEXT_PUBLIC_SUPABASE_URL: ${{ vars.WACRM_NEXT_PUBLIC_SUPABASE_URL }}\n', f'      NEXT_PUBLIC_SUPABASE_URL: {url}\n')
    body = swap(body, '      NEXT_PUBLIC_SUPABASE_ANON_KEY: ${{ secrets.WACRM_NEXT_PUBLIC_SUPABASE_ANON_KEY }}\n', '')
    body = swap(body, '      NEXT_PUBLIC_SITE_URL: ${{ vars.WACRM_NEXT_PUBLIC_SITE_URL }}\n', '      NEXT_PUBLIC_SITE_URL: https://crm.qa.test\n')
    body = swap(body, "      NEXT_PUBLIC_APP_LOCALE: ${{ vars.WACRM_NEXT_PUBLIC_APP_LOCALE || 'en' }}\n", '      NEXT_PUBLIC_APP_LOCALE: es\n')
    body = swap(body, '    steps:\n', SYNTH_STEP)
    body = swap(body, 'name: wacrm-pr188-image-62973a82', 'name: synthetic-pr188-image-62973a82')
    body = swap(body, 'retention-days: 7', 'retention-days: 3')
    return head + body


TARGETS = {
    'pr188-v33-image.yml': ('PR188 V33 rehearsal image (SYNTHETIC, never deploy)', 'https://supabase.qa.test'),
    'pr188-v33-image-other.yml': ('PR188 V33 rehearsal image with OTHER configuration (SYNTHETIC, must be rejected)', 'https://supabase.other.test'),
}


def main():
    audited = (ROOT / 'qa/pr188-v33/audited-pr188-image.yml').read_text()
    assert hashlib.sha256(audited.encode()).hexdigest() == AUDITED_SHA256, 'the audited workflow copy changed'
    for file, (name, url) in TARGETS.items():
        path, text = ROOT / '.github/workflows' / file, derive(audited, name, file[:-4], url)
        if sys.argv[1:] == ['--check']:
            assert path.read_text() == text, f'{file} is not the derivation of the audited workflow'
        else:
            path.write_text(text)
    print('workflows: OK')


if __name__ == '__main__':
    main()
