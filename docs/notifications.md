# Optional notification routes

The cleanup runbook sends a bounded version 1.0 notification envelope to the existing Logic App. The producer selects scalar target/run metadata, terminal status, severity and eleven bounded counts. It excludes per-device results, display names, archive pointers, recovery material, raw failure text and callback addresses. The compact UTF-8 payload is limited to 16 KiB. Its review link uses the fixed Azure portal origin and selected Automation resource path, with no bearer query or recovery link.

Three optional routes run as independent sibling actions:

| Secure Bicep parameter | Payload | Configuration owner |
| --- | --- | --- |
| `logicAppNotificationWebhookUrl` | Entire version 1.0 envelope | Existing downstream receiver; migrate receivers that expected the previous raw summary. |
| `logicAppTeamsWebhookUrl` | Adaptive Card message in `data.teams` | Existing Teams Workflow receiver and its destination. |
| `logicAppEmailWebhookUrl` | `subject`, `text`, `html` in `data.email` | Existing email workflow; its owner selects recipients and sending credentials. |

All three URLs default empty. Existing notification enablement/class defaults, device thresholds and disabling/deletion defaults are unchanged. This feature creates no recipients, connector credentials, Graph grants or sending permissions. Populate only selected HTTPS routes through approved secret-handling deployment input; never commit real URLs. Setting `logicAppNotificationsEnabled=false` removes the workflow and suppresses runbook notifications. Disabling one route does not require extra scopes or prevent the other routes from executing.

The workflow uses secure URL parameters and marks HTTP action inputs and outputs as secure. The workflow also blocks access to run-history payloads because Azure can retain failed HTTP response bodies. Operators can still read run and route statuses. Each enabled route posts independently. For accepted notifications, a final diagnostic action waits for all three route branches and handles their failures so Azure can expose the workflow outputs. Each output contains only the corresponding child HTTP action status, with `Skipped` for a route that did not run. Check the individual route statuses for routing failures. The overall workflow run can succeed even when a route fails. The producer's callback validates HTTPS, refuses credentials/fragments and redirects, sets a timeout, and retries at most three times. Callback errors are sanitized before notification logging.

An HTTP acknowledgement means the request was accepted by that endpoint; it proves neither recipient-visible delivery nor exactly-once processing. Retries may duplicate an accepted request when the response is lost. Receivers should deduplicate the stable `eventId` (`cleanup.<run-guid>`) if their workflow requires it. Review the selected Logic App and receiver run history separately; this feature does not poll destinations or certify delivery. Teams rendering, email sending, Workflow Definition Language expression execution and cross-route runtime failures still require separate authorized native validation.

The local `notification-contracts` 1.0.0 schemas are vendored from immutable reference revision `6dc5841a3156b904b89f0f4ff8d97207a26ec15a`, recorded with exact file hashes in `azd-components.lock.json`. Deployment has no runtime reference dependency. The actual produced envelope is schema-tested; the generic delivery-result schema is retained for future adapters, but the workflow's action-status outputs do not claim to implement it. The generic trigger schema does not replace the trusted runbook producer's bounded projection; owners of the secret callback must not submit arbitrary untrusted formatting payloads.

The Request trigger explicitly enables structural schema validation and accepts POST. The solution-owned `infra/notification-schema.json` inlines the canonical schema's five local references and expresses `schemaVersion` as a one-value enum. Unsupported patterns are enforced by `Check_patterns` actions in `infra/notification-actions.json` before any route can execute. Date/UUID `format` keywords are annotations under the current canonical default dialect and local evaluator, so they are not provider assertions. The canonical files and immutable lock remain unchanged. Tests account for every structural assertion and compare actual compiled pattern expressions with the canonical validator; they do not prove native schema or Workflow Definition Language behavior.

The pattern actions retain the canonical evaluator's single-final-LF allowance for both IDs and namespace strings. They remove at most one final LF from temporary predicate strings only, require nonempty C0-free content for IDs, and check the exact ASCII namespace grammar. Original input strings remain unchanged for routing and full-string length validation. Embedded LF, CRLF, two final LFs, LF-only IDs, and other C0 controls are rejected. Literal percent sequences, spaces, DEL and Unicode in IDs retain canonical acceptance. Native Unicode/codepoint length semantics still need explicit boundary qualification; the adapter must not silently narrow valid Unicode if provider lengths differ.

All route actions depend on a successful common validation stage and fixed HTTP202 acceptance response; the three destination results remain independent. A pattern rejection returns fixed HTTP400 after creating a validation-only receiver run, with zero destination actions permitted. Structural trigger failures can reject before activation, subject to native proof. A validation-action failure or timeout takes a separate fixed HTTP503 response and cannot dispatch. The Request trigger and Query/HTTP actions explicitly configure secure inputs and outputs. The temporary Pattern_inputs Compose configures secure inputs only, which Microsoft documents as also hiding its outputs; Scope carries no secure-data settings because that action type supports neither setting. Native protected-history readback remains mandatory. [Microsoft's secure-data guide](https://learn.microsoft.com/en-us/azure/logic-apps/logic-apps-securing-a-logic-app) documents these trigger/action protections. Fixed statuses contain no provider errors, raw bodies, destinations or tokens.

The adapter cannot claim universal HTTP400 plus zero receiver runs: action-based rejection necessarily creates a run. Native proof must separately establish structural rejection, pattern rejection, validation failure, format-annotation acceptance, Unicode/full-string boundaries, actual response timing, route independence, body projections, child statuses and zero sink work on rejection. The test-only expression model evaluates exact compiled primitives with ordinal string operations and UTF16 indexing; it is explicitly not the native service engine. No new runtime host, Integration Account, validator API, permissions or recipients are introduced.

Native definition validation on 2026-10-11 compared exact source revision `03ae762107e191955227a21b4648d6d252428b99` with a private diagnostic copy using the location-scoped Workflow Validate API. Azure returned HTTP 400 for the original definition with a pattern-constraint rejection diagnostic, and HTTP 200 for a copy removing only the `eventId` and `namespacedName` pattern constraints. Both copies retained `EnableSchemaValidation`. This identifies a provider incompatibility with the pattern-containing definition; it does not prove which pattern alone causes rejection or establish support for the remaining schema keywords. The diagnostic copy is not an accepted production implementation. Preserve equivalent canonical contract enforcement before changing the deployed schema.

The independently reviewed diagnostic used an existing lab resource group and created no resources, grants, callbacks or recipient messages. Both virtual workflow IDs returned HTTP 404 before and after; resource-group metadata and the default subscription remained unchanged. Its sanitized receipt SHA-256 is `2FFE0CA8790773FA3606B7B342B25E409868072FA9F2F422B9DDDB9336F2F1F3`. Definition validation does not establish deployment, runtime request rejection, expression execution, route independence or delivery. This historical diagnostic predates the provider adapter; the current adapter remains a draft pending native enforcement proof.

Offline tests invoke the real producer and dispatcher with secret canaries, inspect the freshly compiled production workflow (resolving its constant ARM variables), and verify sibling routing, secure parameters/action histories, defaults and immutable schema hashes. The adapter adds canonical differential cases, complete projection mapping, fail-closed dependencies and expression-mutation checks. Earlier independent source review and 100-test evidence remain historical. The earlier full registered suite passed 291/291 tests on PowerShell 7.6.6/Pester 5.7.1, with parser/JSON/canonical-schema/view checks and Bicep 0.46.1 ARM byte parity. CLEAN-007 remains proposed pending independent adapter review and native workflow proof. These tests do not prove live service acceptance, rendering or message delivery.


The exact published adapter revision `bf66961ebbbb525839fa5ab04bdde31f45d942cc` also returned HTTP400 from Workflow Validate (receipt SHA256 `08DFC1451935DEC3B652B959E959635B3E7F4AA812F5C563DE0F19875B53A3C6`). The closed diagnostic recorded an unknown provider code and a generic pattern mention; it did not establish the rejection cause. The sole virtual workflow returned404 before/after, with existing-group metadata and default context unchanged. Subsequent primary-document review identified unsupported secure-data settings on Scope and Compose. This compatibility repair removes Scope settings and uses Compose secure inputs alone while preserving Query/HTTP/trigger protections and every expression, schema assertion and dispatch dependency. It addresses a documented configuration incompatibility, not a proven HTTP400 cause; native definition/deployment and protected-history acceptance are still pending. The amended registered suite passes295/295 on PowerShell7.6.6, with no failed/skipped/not-run tests and fresh Bicep0.46.1 ARM parity; independent review of this repair is pending. No native calls were made during this repair.

## Repaired definition acceptance

The exact repaired definition from `49f0c712bab7ad72e78593addaee4df4b5e9a8f6`
passed Azure Workflow Validate with HTTP 200. Its definition SHA-256 is
`8CC937243A3D1753ADA4AC927B5C3515CAD5BFC8C3C11A36B7B102373D8FCD1C`.
The independently reviewed diagnostic used no resource mutations; the exact
virtual workflow was absent before and after, and the group/default context
was unchanged. Earlier HTTP 400 receipts remain preserved; their specific
cause is unproven.

This is definition acceptance. Native schema and pattern enforcement, Unicode
code-point boundaries, protected history, route status/output expressions,
sibling failure independence, and recipient-visible delivery still need proof.
CLEAN-007 remains proposed.

## Synthetic setup attempt and cleanup

The independently reviewed synthetic attempt on 2026-10-11 created three owned
workflows from source `49f0c712bab7ad72e78593addaee4df4b5e9a8f6`. All three
received successful PUT/version acknowledgments and matching public GET checks,
including the source definition's empty secure defaults. This confirms the
tested setup projection, not readback of hidden route values.

Execution stopped with `EndpointRejected` at `CreateExactCandidate` before any
runtime case or candidate invocation. The cause remains unproven. The receipt
records zero cases, candidate invocations and receiver runs; it supplies no
native schema/pattern/Unicode enforcement, route status/output, sibling failure
independence, projection, protected-history or recipient-delivery evidence.

The reviewed cleanup recorded one acknowledged exact owned-group DELETE and
four exact final HTTP404 observations, with the default context unchanged.
Twenty-one inherited role assignments were counted and untouched; zero owned
or outside assignments were recorded. These are the bound harness's observations,
not an independent fresh API read or a broader resource-absence claim.

Receipt SHA-256: `39F96EE62B1D2E4EC0D1CAE1A1777330FFC2EC8380362EFA5B679466DE3DA471`.
Independent terminal review SHA-256:
`F0CB4BD8008A37CB810BCEA89D87A98373CFC809AD1BF851AE92462C80B01006`.
Prior failed artifacts remain preserved. CLEAN-007 remains proposed with its
original acceptance gates and the runtime/delivery proof still outstanding.

## Partial runtime observation

A second independently reviewed attempt on 2026-10-11 used the unchanged
source `49f0c712bab7ad72e78593addaee4df4b5e9a8f6`. One RouteA candidate
callback returned HTTP202 and produced a native-version-bound run with
`observedAccepted=true`. Exact scoped action history recorded
`Post_notification=Failed`, `Post_teams=Succeeded` and `Post_email=Skipped`.

The attempt then stopped with `UnclassifiedRuntimeFailure` before output and
projection qualification. Its cause remains unproven; the reused
`CandidateCallback` stage does not identify the failing operation. RouteA is
incomplete and nineteen cases did not run. Child/output status and
receiver-attempt evidence arrays are empty. `receiverRuns=0` is a stale
pre-case counter, not proof of zero actual receiver work. No receiver hashes,
full native contract suite, output/projection acceptance, recipient delivery
or protected-history proof was obtained.

Reviewed cleanup recorded one acknowledged exact owned-group DELETE and four
exact final HTTP404 observations, with the default context unchanged.
Twenty-one inherited roles were counted and untouched; zero owned/outside
roles were recorded. These are bound harness observations, not independent
fresh API readbacks or a broader absence claim.

Receipt SHA-256: `302E37A758DF74758CF5C30516A7A53699B9BE476293119FF944CC6CE5BA920B`.
Independent terminal review SHA-256:
`BA55A55665499C05754C485ADD67D0E556EF84AB61A4AE1EE49D972C9BFB7B2B`.
The earlier attempts remain preserved. CLEAN-007 remains proposed with its
original acceptance and remaining native/runtime/delivery gates.

## Output availability in the third attempt

The third independently reviewed synthetic attempt on 2026-10-11 retained one
RouteA HTTP202/native-version-bound accepted run and all three exact child
statuses: `Post_notification=Failed`, `Post_teams=Succeeded` and
`Post_email=Skipped`. Source `49f0c712bab7ad72e78593addaee4df4b5e9a8f6`
remained unchanged.

At `NativeOutputValidation`, the strict gate stopped with
`OutputStatusUnavailable`. The `envelopeRouteStatus` map/entry and String type
were present, its value field was missing, and no error field was present.
These flags describe availability only. They do not establish why the value
was missing, a hidden value, protected history, or the cause of the previous
unclassified failure. No protected content was fetched to bypass this gate.

Output and receiver-attempt evidence arrays remained empty, no receiver hashes
qualified, and nineteen cases did not run. `receiverAccounting` was
`NotEnumeratedAfterDispatch`; its zero receiver counter is stale rather than
proof of zero receiver work. RouteA and full native acceptance are incomplete.

Reviewed cleanup recorded one acknowledged exact owned-group DELETE, four
exact final HTTP404 observations and unchanged default context, with
twenty-one inherited roles untouched and zero owned/outside roles recorded.
These are scoped bound harness observations, not independent fresh API reads
or a broader absence claim.

Receipt SHA-256: `6B2543D9F6F32DB9F6C6DE31368CC7FC8C79042A63826D4DF3BB52C91E6ED1AD`.
Independent terminal review SHA-256:
`700A874285877FB3123B86AC20FF5E1736C67124EE14BF7110AB3996957A88AA`.
All earlier attempts remain preserved. CLEAN-007 remains proposed with its
original acceptance and remaining output/runtime/projection/history/delivery gates.

## Deferred outputs and receiver proof in the fourth attempt

The fourth independently reviewed synthetic attempt on 2026-10-11 retained one
RouteA HTTP202/native-version-bound accepted run and all three exact child
statuses: `Post_notification=Failed`, `Post_teams=Succeeded` and
`Post_email=Skipped`. Source `49f0c712bab7ad72e78593addaee4df4b5e9a8f6`
remained unchanged.

All three declared output entries had exact String type, a missing value field
and no error field. These `MissingValue` observations stayed failed output
qualifications. The bounded harness deferred them only to collect independent
evidence; it did not infer or substitute evaluated values.

At `ReceiverProjections`, the attempt stopped with `UnclassifiedRuntimeFailure`
before any completed receiver-attempt hash. The historical cause is unknown.
No receiver hashes qualified, RouteA remains incomplete and nineteen cases
did not run. `receiverAccounting=NotEnumeratedAfterDispatch` means its zero
receiver counter is stale, rather than proof of zero receiver work.

Final proof counters remained `PendingFinalSourceBoundAggregation` with
`requiredOutputsComplete=false`. The zero final deferred-pair counter is not
an aggregation of the three separately recorded per-case deferrals. Native
acceptance, evaluated outputs, projection qualification, protected history
and delivery remain unproven.

Reviewed cleanup recorded one acknowledged exact owned-group DELETE, four
exact final HTTP404 observations and unchanged default context, with
twenty-one inherited roles untouched and zero owned/outside roles recorded.
These are scoped bound harness observations, not independent fresh API reads
or a broader absence claim.

Receipt SHA-256: `9E504465662663F023E90014B853F31F5F4ED5BF874425E2BED51FAE7FC16BF0`.
Independent terminal review SHA-256:
`FBB6708341133A7949F37CCF6E9F864ED7FE24B7118382299923A12EF584094E`.
All earlier attempts remain preserved. CLEAN-007 remains proposed with its
original acceptance and remaining output/runtime/projection/history/delivery gates.

## Complete synthetic case accounting with remaining output qualification

Two further synthetic attempts on 2026-10-11 used unchanged production source
`49f0c712bab7ad72e78593addaee4df4b5e9a8f6`.

The earlier attempt stopped before the first case with
`RuntimeTransportRejected` at `CreateSynthetic500`. It retained two creation
intents and no workflow PUT acknowledgment or safe HTTP status. The cause is
unknown; neither an intent nor the wrapped error proves request dispatch,
timeout or provider rejection. No cases or output/projection evidence qualified.

The final attempt completed all twenty fixed synthetic cases and their
independent gates, with twenty candidate invocations and complete terminal
accounting for thirty owned synthetic receiver runs. Version-bound decisions,
child statuses and exact owned fake-receiver canonical semantic projection hashes qualified for these
fixtures. `schemaProjectionCasesComplete=true` records this bounded fixture
suite, including its packed dimensions; it does not prove every field boundary
independently or message delivery to real recipients.

Final source-bound aggregation observed fifteen of twenty-four distinct required
output pairs. Nine exact String entries with missing values and no error field
remained deferred failed qualifications; no values were inferred or substituted.
The process exited nonzero with `RequiredOutputsIncomplete` at
`RequiredOutputQualification`. `nativeAcceptance=false` and
`historyProtection=PendingAuthoritativeEvidence` remain explicit. Complete
required evaluated outputs and protected-history acceptance are still open.

Each attempt recorded one acknowledged exact owned-group DELETE, four exact
final HTTP404 observations and unchanged default context, with twenty-one
inherited roles untouched and zero owned/outside roles recorded. These are
scoped bound harness observations, not independent fresh API reads or broad
absence claims.

Earlier receipt SHA-256:
`B42F034DAD991FB492352C30D2124CB7FFFE39C5B5810391AC1270407906B904`.
Earlier independent terminal review SHA-256:
`2ED3759BA5ECC51D8AD247AA80D10830D67CE8280B1755E752F72B48FB14E586`.
Final receipt SHA-256:
`D1EF99D19E21EEBF763D2F0611B379999BAC9F160B767756CB81436516C1B341`.
Final independent terminal review SHA-256: `C9E899480ABB09B7291774A1191A42A6290F8539DDD7DAE32D502440E1B5D89D`.
All earlier attempts remain preserved. CLEAN-007 remains proposed with its
original acceptance; completed synthetic gates do not close its remaining
output/history qualification or recipient-visible delivery checks.

## Route output diagnostics follow-up

On 2026-12-16, disposable Azure Logic Apps reproduced the missing values on
`001ba29`. A synthetic receiver returned HTTP400 while a sibling receiver
returned HTTP200. Azure recorded both child action statuses, but the failed run
returned none of its three declared output values.

The compiled workflow with the diagnostic action returned all three evaluated
values when each route failed in turn and when all routes succeeded. The
pattern-rejection control kept HTTP400 and skipped all routes before and after
the change. The synthetic receivers accounted for six successes and three
intentional failures. These cases used synthetic payloads and receivers.

Separate history checks used synthetic request and response markers. With only
the action-level security settings, Azure withheld successful HTTP payloads
but returned failed receiver response bodies. The workflow now also denies
history-content access through the Logic Apps contents IP restriction. Azure
confirmed the compiled restriction and returned HTTP 401 for history content
from all three intentionally failed routes. The original request still returned
HTTP 202 and each route remained visible as `Failed` in the workflow outputs.
Recipient-visible Teams rendering and email delivery remain open.
[Logic Apps history-content controls](https://learn.microsoft.com/en-us/azure/logic-apps/set-up-security-permissions)

## Per-case qualification diagnostics

When qualifying synthetic routes, bind the run to the exact source revision and
retain the ordered synthetic case plan privately. Compute its SHA-256 from the
exact plan bytes. Keep callback URLs, recipients, payloads, and customer data
out of that plan.

The offline recorder in `tools/qualification/notification_evidence.py` takes
the source revision, plan digest, and a new private directory. Wrap each case in
`with recorder.case() as case` in plan order. Record the
`RequiredOutputQualification` stage and call `case.observe_outputs()` with the
exact run's evaluated output map immediately after readback. Follow with
`case.observe_child(output_name, status)` after each individual child read.
Advance to `ReceiverProjections` and `ProtectedHistory` in order before those
checks. The recorder rejects skipped or backward stages and requires an output
declaration checkpoint before advancing to receiver projections. Missing or
invalid declarations remain recorded observations. The probe still decides
which outcomes satisfy its case plan.
Allow a failing assertion or interruption to leave the case context before
handling it so the recorder can retain the terminal state.

Each checkpoint replaces `notification-evidence.json` atomically and holds
only the case ordinal, stage, result, fixed route names, allowlisted status
values, and presence and comparison flags. A hard stop may leave an
`InProgress` checkpoint. A missing value and a present value with an unknown
status remain distinct. The recorder does not infer evaluated outputs from
child status or save exception messages, callback URLs, recipient details,
request or response bodies, or Azure run identifiers. Run the offline tests
with `python3 -B -m unittest discover -s tools/qualification`.

For an offline check of the required pairs, pass the saved checkpoint bytes,
the exact reviewed plan bytes, and the expected source commit to
`verify_required_pairs` from `tools/qualification/verify_notification_evidence.py`.
For this verifier, the plan is a JSON array of accepted cases. Each case is an
array of expected envelope, Teams, and email statuses in that order, for
example `[["Succeeded","Skipped","Skipped"]]`. Use the SHA-256 of those exact
plan bytes when constructing the recorder. The verifier returns the full pair
count or raises `ValueError`. Keep rejection controls such as HTTP 400 in
separate evidence. The checkpoint pair count does not verify HTTP responses,
provider run identity, receiver capture, protected history, or human delivery.

This tool records observations for future runs. The October 2026 case-level
evidence remains required for the nine originally deferred pairs under
[CLEAN-007](https://github.com/nathanmcnulty/azd-device-cleanup/issues/25).

### Checking the proposed eight-case replacement offline

Use `verify_current_matrix` in the same verifier for this narrower check. The
replacement still needs owner approval. The proposed plan has the following
order, with each row encoded as three status strings in a JSON array.

| Case | Envelope | Teams | Email |
| --- | --- | --- | --- |
| all-success | Succeeded | Succeeded | Succeeded |
| all-failure | Failed | Failed | Failed |
| all-skipped | Skipped | Skipped | Skipped |
| mixed-envelope-failed | Failed | Succeeded | Skipped |
| mixed-teams-failed | Skipped | Failed | Succeeded |
| mixed-email-failed | Succeeded | Skipped | Failed |
| teams-only | Skipped | Succeeded | Skipped |
| email-only | Skipped | Skipped | Succeeded |

The exact plan bytes are the JSON array of those arrays without case names,
UTF-8 without BOM, two-space indentation and a final LF, as in
`test_current_matrix.py`. SHA-256 is
`63fd1316254f3541a23c39f2fd23ee1cbf2182f3f290003c2e35d2907f4249a1`.
A change to this matrix needs a new review and pin.

Pass checkpoint, plan and private readback JSON bytes, in that order. Supply
three independent keyword arguments from outside those documents.

- `source_revision` is the selected workflow source commit (40 lowercase hex).
- `approved_plan_sha256` comes from the reviewed plan approval.
- `expected_runs` maps each recorded case name to its distinct provider run
  fingerprint from the independent invocation record. Use lowercase SHA-256
  hex of the exact UTF-8 full workflow run resource ID, without normalization.
  Keep the IDs and fingerprints private.

The readback document contains only integer `schemaVersion` 1, `sourceRevision`,
`casePlanSha256`, `checkpointSha256` (exact recorder file bytes) and ordered
`cases`. Each case has `name`, `evaluated` and `children`. The evaluated read has
`runSha256` and `outputs`, the three named evaluated entries with their actual
`type` and `value`. Preserve missing fields and error presence (an empty
`error` marker suffices to fail). Each of the three ordered child reads has
`action`, `runSha256` and `status`. Derive each observation's fingerprint from
its own returned run identity, using the parent run of each exact HTTP action.
Never copy the expected fingerprint onto observations or backfill a checkpoint
from the plan. Even `Skipped` requires an explicit read. Compose diagnostics
and expression fallbacks cannot supply missing evidence.

Only eight completed cases return 24. All rejections raise `ValueError`.
`RequiredOutputsIncomplete` identifies missing or invalid pairs or readbacks.
`DownstreamFailure` identifies a recorded receiver or history failure after
all recorded pairs checked out. A stopped prefix needs only its recorded run
pins for this diagnosis and cannot pass. Invalid bindings, interruptions and
unfinished cases also cannot pass. Preserve the original checkpoint on failure.

This checks consistency of supplied records. It cannot authenticate their
origin, establish authorization, recover the historical nine pairs or prove
HTTP rejection, receiver capture, protected-history denial, cleanup or
recipient-visible delivery. Those checks remain separate.
