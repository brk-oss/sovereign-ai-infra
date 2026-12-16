"""Mint a Microsoft Entra token for Foundry and store it in the Secret Agent Router sends upstream.

Agent Router v1.3.0 can't use a managed or workload identity for Azure backends, and Foundry has local
keys disabled. This job runs under a Kubernetes service account federated with a user-assigned identity
(Azure workload identity), exchanges the projected service account token for an Entra access token for
https://cognitiveservices.azure.com, and patches the `apiKey` field of one Secret. A BackendSecurityPolicy
of type APIKey sends that value as `Authorization: Bearer <token>`.

Standard library only. Never prints the token.
"""

import base64
import datetime
import json
import os
import ssl
import sys
import urllib.error
import urllib.parse
import urllib.request

SCOPE = "https://cognitiveservices.azure.com/.default"
SA_DIR = "/var/run/secrets/kubernetes.io/serviceaccount"


def read(path):
    with open(path, encoding="utf-8") as f:
        return f.read().strip()


def entra_token():
    authority = os.environ.get("AZURE_AUTHORITY_HOST", "https://login.microsoftonline.com/").rstrip("/")
    body = urllib.parse.urlencode({
        "client_id": os.environ["AZURE_CLIENT_ID"],
        "grant_type": "client_credentials",
        "scope": SCOPE,
        "client_assertion_type": "urn:ietf:params:oauth:client-assertion-type:jwt-bearer",
        "client_assertion": read(os.environ["AZURE_FEDERATED_TOKEN_FILE"]),
    }).encode()
    url = f"{authority}/{os.environ['AZURE_TENANT_ID']}/oauth2/v2.0/token"
    with urllib.request.urlopen(urllib.request.Request(url, data=body), timeout=30) as resp:
        payload = json.load(resp)
    return payload["access_token"], int(payload.get("expires_in", 0))


def patch_secret(name, token, expires_in):
    now = datetime.datetime.now(datetime.timezone.utc)
    expires = now + datetime.timedelta(seconds=expires_in)
    patch = {
        "metadata": {"annotations": {
            "sovereign-ai/rotated-at": now.isoformat(timespec="seconds"),
            "sovereign-ai/expires-at": expires.isoformat(timespec="seconds"),
        }},
        "data": {"apiKey": base64.b64encode(token.encode()).decode()},
    }
    namespace = read(f"{SA_DIR}/namespace")
    url = f"https://kubernetes.default.svc/api/v1/namespaces/{namespace}/secrets/{name}"
    req = urllib.request.Request(url, data=json.dumps(patch).encode(), method="PATCH", headers={
        "Authorization": f"Bearer {read(f'{SA_DIR}/token')}",
        "Content-Type": "application/merge-patch+json",
    })
    ctx = ssl.create_default_context(cafile=f"{SA_DIR}/ca.crt")
    with urllib.request.urlopen(req, context=ctx, timeout=30) as resp:
        resp.read()
    return expires


def main():
    secret = os.environ.get("TOKEN_SECRET_NAME", "foundry-token")
    try:
        token, expires_in = entra_token()
        expires = patch_secret(secret, token, expires_in)
    except urllib.error.HTTPError as e:
        # The response body can echo request details but never the token we are minting.
        print(f"token rotation failed: HTTP {e.code} {e.reason} from {e.url.split('?')[0]}", file=sys.stderr)
        return 1
    print(f"rotated secret {secret}; token expires {expires.isoformat(timespec='seconds')}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
