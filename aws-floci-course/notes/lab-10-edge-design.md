# USMS transcript delivery: edge design

Lab 10, Exercise 4. A design for the registrar's five requirements, to be implemented on real AWS. Nothing here was run; where I am unsure that a feature behaves as described, I say what I would verify and how.

## 1. Where each piece of logic runs

| Logic | Runs as | Why |
|---|---|---|
| **Session-token check, and reject before the origin** | **CloudFront Function, viewer-request** | It has to run on every request, before the cache, and must cost no origin trip. That is exactly the viewer-request trigger. The USMS portal issues an HMAC-signed (HS256) session token, and CloudFront Functions' `crypto` module can verify an HMAC in well under its time budget, with the signing key in **CloudFront KeyValueStore**. It runs at every edge location for about a sixth of Lambda@Edge's per-request price. *Verify first:* that the `cloudfront-js-2.0` runtime's `crypto.createHmac` covers HS256 and fits within the compute-utilisation limit on a real token. If it does not, or the portal moves to RS256 with keys fetched from a JWKS endpoint, this becomes **Lambda@Edge viewer-request** (it needs a network call) |
| **Token subject matches the transcript asked for** | Same function | The cache key below excludes the token, so a cached transcript would otherwise be served to anyone with any valid token. The check compares the token's `sub` with the student id in the URI. It runs on cache **hits** too, because viewer-request fires before the cache |
| **URI normalisation (lower case)** | Same function | A string rewrite, and it must happen before the cache key is computed. Folding it into the same function costs no extra invocation |
| **Security headers** | **A CloudFront response headers policy**, not a function | HSTS, `X-Content-Type-Options`, `X-Frame-Options` and `Referrer-Policy` are static. A managed response headers policy adds them with no code and no invocation charge. The lab's `usms-edge-origin-response` taught the trigger-point reasoning, but in production no code beats cheap code |
| **Cache-Control for transcripts** | A **cache policy** (TTLs), plus `Cache-Control` set as **object metadata at upload** by the registry workflow | The origin then states its own freshness, and no function runs on the response path |
| **Invalidate on correction** | **Regional Lambda** on S3 `ObjectCreated` (the existing `usms-transcript-notifier`, extended) | Nobody is waiting, and it calls another AWS API (`cloudfront:CreateInvalidation`), which is a regional task. See section 3 |
| **Refusal report by faculty** | **Regional and batch**: CloudFront standard logs in one S3 bucket, queried by Athena on a schedule | Not on the request path at all. See section 4 |
| **Survive an edge location that cannot reach the origin** | **CloudFront origin group (origin failover)** to a replica bucket in a second region, plus `stale-if-error` | A routing feature of CloudFront, not code. See section 5 |

So the design has **one** edge function, a CloudFront Function, and Lambda@Edge only as the documented fallback.

## 2. The cache key

**Cache key = the normalised URI path, and nothing else.** No cookies, no query string, no `Authorization` or session header, no `User-Agent` or `Accept-Language`. Compression is normalised by the cache policy's gzip and Brotli settings, not by forwarding `Accept-Encoding` raw.

What I would deliberately **not** put in the key:
- **The session token or `x-usms-student`.** Every session would get its own cached copy of the same transcript, and the hit rate would collapse to roughly zero. The lab's Step 15 config forwards `x-usms-student`, and this design removes it. That is safe **only because** authorisation is enforced at viewer-request on every request, including hits, and binds the token to the URI's student id.
- **Cookies.** The portal's analytics cookies would fragment the cache the same way.
- **Query strings.** `?v=…` from a link-tracking tool must not create a new copy.

## 3. Five-minute corrections without re-fetching unchanged transcripts

The two requirements pull in opposite directions: a short edge TTL makes corrections fast but re-fetches unchanged transcripts, and a long one is cheap but serves corrections late. They can both be met by **separating the browser's cache from the edge's**:

- **Browser: `max-age=300`.** No viewer holds a copy for more than five minutes.
- **Edge: a long TTL (`s-maxage=86400`), plus event-driven invalidation.** When the registry uploads a corrected transcript, S3 `ObjectCreated` fires the regional notifier. It calls `CreateInvalidation` for exactly that one path, so the edge drops the stale copy within the invalidation's propagation time. Unchanged transcripts are never re-fetched, because nothing invalidates them.

**The second defensible answer is revalidation instead of invalidation.** Set `s-maxage=300` with no invalidation, and let CloudFront revalidate with the object's `ETag`. For an unchanged transcript S3 answers `304 Not Modified` with no body. That is still an origin request every five minutes per hot object, but no re-download. It is simpler (no moving part on the write path) and costs more requests.

**What I would measure first:** how often corrections happen, and how long a single-path invalidation takes to complete (p50 and p99, from `CreateInvalidation` to `Completed`).
- If corrections exceed the 1,000 free invalidation paths a month by a wide margin, I switch to the revalidation answer.
- If invalidation p99 is close to five minutes, the browser's 300 s plus the edge's lag breaks the requirement, so I drop browser `max-age` to 60 s.

## 4. Where the refusal report comes from

Lambda@Edge logs land in **the region nearest each viewer** (`/aws/lambda/us-east-1.<fn>` in `ap-south-1`, `eu-west-1` and so on). A report built from function logs would have to query every region and merge, and would miss any region nobody thought to include. So the report does **not** come from function logs. It comes from **CloudFront standard access logs**, which the distribution writes to **one** S3 bucket in one region whatever edge served the request. Each refusal is a log line with `sc-status = 403` and the requested `cs-uri-stem`.

A scheduled **Athena** query, a regional job:
1. counts 403s on `/transcripts/*`;
2. extracts the student id from the URI;
3. joins it to a student-to-faculty table exported from the registry;
4. writes a weekly CSV for the Dean's office.

The CloudFront Function's `console.log` goes to CloudWatch Logs in `us-east-1` only, which is useful for debugging but not needed for the report. *Verify:* the log field names of standard logging v2, and that a 403 generated by a viewer-request function is logged with that status (I expect it is, because CloudFront logs the response it sent).

Refused requests with **no** token have no student, so they are reported as a separate "unauthenticated" row. That is a limitation to agree with the Dean, not to hide.

## 5. The requirement an edge function is the wrong tool for

**Surviving an edge location that cannot reach the origin.** It is tempting to have an origin-response function catch the 5xx and serve something, but the function can only rewrite a response. It cannot invent the transcript, and it runs in the same place that just failed. The right tools are CloudFront features:

- **Origin failover:** an origin group whose primary is `usms-student-data` (`us-east-1`) and whose secondary is a **Cross-Region Replication** copy in a second region, failing over on 500, 502, 503, 504 and 403 from the origin.
- **Serving stale on error:** `Cache-Control: stale-if-error=86400` on the objects, so a cached transcript is still served while the origin is unreachable. *Verify:* CloudFront's current support for `stale-if-error`, by testing against a deliberately failing origin before relying on it.

The **refusal report** is the other wrong fit: it is not on the request path at all, so it belongs in section 4's regional batch job, not in any edge function.

## Risks I would watch

- **The token check is the whole security boundary for cached transcripts.** A bug in the `sub`-matches-URI comparison serves one student's transcript to another from cache. It needs unit tests over normalisation edge cases (case, `%2F`, `..`, a trailing slash) before launch, and a canary distribution.
- **KeyValueStore key rotation.** Hold two signing keys during rotation and accept either, or every session breaks at the switch.
