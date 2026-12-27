# Post-v1 follow-up

> Track current work in [GitHub Issues](https://github.com/nathanmcnulty/azd-device-cleanup/issues).
> This document preserves earlier planning context.

- [ ] Add optional Intune cleanup after successful archive + Entra delete.
- [ ] Add optional Defender for Endpoint cleanup after successful archive + Entra delete.
- [ ] Add more dynamic groups, such as `NotOnboarded` and `Unmanaged`, in addition to the stale groups.
- [ ] Review additional bounded archive lookup keys after operational recovery evidence identifies a concrete need.
- [ ] Add richer Teams/email formatting and destination-specific routing on top of the Logic App notification workflow.
- [ ] Revisit archive payload size and retention guidance if advanced-hunting metadata grows in larger tenants.
