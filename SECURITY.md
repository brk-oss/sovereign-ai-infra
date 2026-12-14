# Security Policy

This repository contains Infrastructure-as-Code templates (Bicep/ARM) and scripts for deploying sovereign AI infrastructure on public clouds. Please handle security findings responsibly.

## Reporting a Vulnerability

If you discover a security vulnerability, misconfiguration, or insecure default in these templates or scripts, please report it privately by email to **oss-security@commons.brk.tech** (or via GitHub private vulnerability reporting once enabled on this repository).

**Please do not open a public GitHub issue for a security vulnerability.**

We will acknowledge receipt of your report and coordinate with you on next steps.

When reporting a vulnerability, please include:
- A clear description of the vulnerability or misconfiguration and its potential impact.
- The affected template, module, or script path.
- Steps to reproduce or a minimal example, if applicable.
- Any suggested remediation or workaround.

Please do not include real credentials, secrets, subscription IDs, or other sensitive environment data in your report.

## Security Expectations for Contributions

Templates and scripts in this repository should:
- Follow least-privilege principles for RBAC roles, identities, and network access.
- Avoid hardcoded secrets, keys, or credentials.
- Use secure defaults for encryption, authentication, and network isolation wherever supported.
