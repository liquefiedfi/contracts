# Security

## Reporting a vulnerability

Please report vulnerabilities privately through GitHub: open the repository's **Security** tab and choose
**Report a vulnerability**. You can also email info@liquefied.finance. Do not open a public issue or pull request
for a security problem.

Include the contract, the function, the steps to reproduce and, where you can, a Foundry test that shows the issue.
We will confirm receipt and keep you updated while we investigate.

## Scope

In scope: the contracts in `src/` as deployed on Base, at the addresses in `deployments/base.md`.

Out of scope:
- `test/`, including the mocks
- the deploy scripts in `script/`
- Aero's and Morpho's own contracts; `src/interfaces/` only describes them
- the website and its infrastructure
