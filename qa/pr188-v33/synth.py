"""Synthetic keys shared by the image workflow and the rehearsal. Derived from the commit id: public, worthless outside this lab."""
import base64
import hashlib
import hmac
import json
import os


def _b64(data):
    return base64.urlsafe_b64encode(data).rstrip(b'=').decode()


def secret(sha=None):
    return hashlib.sha256(('pr188-v33-synthetic-only|' + (sha or os.environ['GITHUB_SHA'])).encode()).hexdigest()


def token(role, sha=None):
    body = _b64(json.dumps({'alg': 'HS256', 'typ': 'JWT'}).encode()) + '.' + _b64(json.dumps({'role': role, 'iss': 'rblab', 'exp': 4102444800}).encode())
    return body + '.' + _b64(hmac.new(secret(sha).encode(), body.encode(), hashlib.sha256).digest())
