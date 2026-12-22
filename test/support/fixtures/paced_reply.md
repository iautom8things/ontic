The poller is healthy again. The backlog cleared at 09:42, and nothing has failed since the retry fix went out.

## What happened

At 02:10 the Salesforce poller started getting 429s from the bulk API. Each failed batch went back on the queue with no delay, so the next run asked for the same records again and hit the same limit. By 06:00 the queue held 18,400 records and the oldest was four hours behind.

The retry code treated a 429 like any other error. It never read the `Retry-After` header, and the backoff it did have was capped at 2 seconds, which is far below the window Salesforce enforces for bulk queries.

**Timeline**

- 02:10 first 429 on the contacts sync
- 02:14 the queue passes 1,000 records
- 04:30 the on-call alert fires for queue age
- 06:05 Zuri pauses the contacts sync by hand
- 08:50 the fix merges and deploys
- 09:42 the backlog reaches zero

## The fix

The change reads `Retry-After` when Salesforce sends it and otherwise backs off exponentially from 5 seconds, with jitter, up to 10 minutes. A batch that keeps failing goes to a dead letter table after six tries instead of looping forever.

```elixir
defmodule Poller.Backoff do
  @base_ms 5_000
  @cap_ms 600_000

  def delay(attempt, retry_after \\ nil)

  def delay(_attempt, retry_after) when is_integer(retry_after),
    do: retry_after * 1_000

  def delay(attempt, nil) do
    exp = min(@base_ms * Integer.pow(2, attempt), @cap_ms)

    exp + :rand.uniform(div(exp, 4))
  end
end
```

The tests cover the header path, the cap and the dead letter hand-off. They run in 1.4 seconds.

## What I checked

1. The queue is empty and has stayed empty for 40 minutes.
2. No 429 since 08:52, across three sync runs.
3. The dead letter table holds 12 records, all from one malformed account.
4. Run times are back to the usual 90 seconds.

The 12 dead letters all point at account `001Dn00000Kq7PzIAJ`, which has a billing address longer than the field allows. That is a data problem in Salesforce, not a poller problem, and retrying will never fix it.

| Sync | Runs since fix | Failures | Median time | Records |
|---|---|---|---|---|
| Contacts | 3 | 0 | 88s | 14,210 |
| Accounts | 3 | 0 | 61s | 2,904 |
| Opportunities | 2 | 0 | 104s | 1,286 |
| Activities | 3 | 0 | 47s | 9,577 |

### Why the alert came late

The queue age alert fires at three hours. The queue was growing from 02:14, but the age only passed three hours at 04:30 because the first stuck records were from 01:30. A size alert would have fired at 02:14.

I'd add a second alert on queue size over 2,000 records for 15 minutes. It would have caught this one two hours earlier, and it does not fire on the nightly batch, which peaks at 1,600.

## What is left

- **Dead letters.** Someone has to fix the account's billing address in Salesforce, then replay the 12 records. I can draft the request to the RevOps team if you want.
- **The size alert.** A two-line change in the monitors repo. I can open the PR.
- **The postmortem.** Zuri asked for one by Friday. I have the timeline and the cause; it needs your read on whether to mention the paused sync.
- **Rate limit headroom.** We use about 70 percent of the daily bulk API allowance on a normal day. Adding the activities backfill next week would push that over 90 percent.

### On the backfill

The backfill plan assumes the old 2 second retry, which would have hit the same wall. With the new backoff it will finish, but slower. Here is the estimate at the current allowance:

```text
records        41,000
batch size        200
batches           205
calls per batch     3
spare calls/day 4,500
days to finish      1 (if nothing else runs)
days, realistic     3
```

Three days is fine if it starts Monday. If it has to finish before the quarter close, we should ask Salesforce for a temporary limit raise, which takes them about a week.

## Questions for you

1. Should the dead letter replay wait for RevOps, or should I fix the address myself? I have write access but it is a customer record.
2. Do you want the size alert at 2,000 records, or lower?
3. For the postmortem, do we name the paused sync as a mitigation or as a mistake? Pausing it stopped the 429s but also stopped new contacts for three hours.

## Notes from the code review

The reviewer raised two points. Both are addressed in the merged change.

- The jitter could push the delay past the cap. It now clamps after adding jitter:
  ```elixir
  min(exp + jitter, @cap_ms)
  ```
- The dead letter write was outside the transaction that removes the batch from the queue, so a crash between them could lose records. Both now run in one transaction.

A third point, about logging every retry, I left as it was. At the old rate that would have been 40,000 log lines in four hours. The change logs the first retry of each batch and every sixth one after it, which is enough to see a loop without filling the index.

### Things I did not change

- The batch size stays at 200. Larger batches would cut calls but make each failure cost more.
- The schedule stays at every 5 minutes.
- The accounts sync still uses the REST API, not bulk. It never got close to the limit.

## How to read the dashboard now

The poller dashboard has three new panels. The first shows retries per run, which should sit at zero. The second shows the dead letter count, which should only grow when a record is bad. The third shows the share of the bulk allowance used today.

If retries climb above 50 in a run, something is pushing the limit again. Check the allowance panel first: if it is near 100 percent, another integration is using our quota. If it is low, Salesforce is throttling for another reason, and their status page is the next place to look.

## The longer view

This is the third rate limit incident this quarter. The other two were the Zendesk import in October and the Slack export in November. Each time, a client that retried without honoring the server's back-off signal turned a short limit into a long outage. Each fix was local to one client.

A shared HTTP client with one backoff policy would have prevented all three. Req already supports `retry: :transient` with `retry_delay`, and it honors `Retry-After` out of the box. Moving the three clients onto it is about two days of work, and most of that is tests.

I'd put it on the board as a medium priority item for January. It is not urgent now that each client is fixed, but the next new integration will make the same mistake unless the default is right.

## Summary

The poller is fixed and the backlog is gone. The cause was retries that ignored the rate limit. Twelve records wait on a data fix, the alert should get a size threshold, and the postmortem needs your call on how to describe the paused sync. The longer fix is one HTTP client with a shared backoff policy, which I'd schedule for January.

I'll keep watching the retry panel through tonight's runs and tell you if anything moves.

## Appendix: the loop in numbers

Between 02:10 and 06:05 the poller made 9,812 bulk calls. Of those, 9,644 got a 429. The remaining 168 went through, mostly in the first minute of each new limit window, before the queued retries used it up again.
- Calls per minute peaked at 61, against a steady state of 4.
- The median batch was retried 47 times.
- The worst batch was retried 211 times and never went through until the fix.

**By sync**

| Sync | Calls | 429s | Through | Worst batch |
|---|---|---|---|---|
| Contacts | 6,120 | 6,031 | 89 | 211 retries |
| Accounts | 1,404 | 1,377 | 27 | 64 retries |
| Opportunities | 1,288 | 1,262 | 26 | 58 retries |
| Activities | 1,000 | 974 | 26 | 51 retries |

The contacts sync did most of the damage because it runs first in each cycle and its batches are the largest.

### Replaying the dead letters

Once the address is fixed, the replay is one command per batch. I'd run them one at a time and check each before the next:

1. Fix the billing address on the account in Salesforce.
2. Replay the first batch:
   ```sh
   bin/poller replay --batch dl-0412 --dry-run
   bin/poller replay --batch dl-0412
   ```
3. Check the contacts table for the 200 records of that batch.
4. Replay the other eleven the same way.

If any replay fails, it goes back to the dead letter table with its error, and nothing else moves.

### What the size alert looks like

The monitors repo defines alerts as data. The new one is three lines:

```yaml
- name: poller-queue-size
  query: max(poller_queue_size) > 2000
  for: 15m
```

It pages the same rotation as the age alert. I would not add a second page target; one alert per incident is enough, and the age alert can move from page to ticket once the size alert has run for a month without noise.

## Who knows what

- Zuri knows about the incident and the fix, and paused the sync.
- RevOps does not know about the bad address yet.
- The support team saw two tickets about missing contacts this morning. Both are answered; the contacts appeared after the backlog cleared.
- Nobody outside engineering knows about the rate limit headroom question for the backfill.

I can write the support team a short note on what customers saw and when it ended, if that helps them close the tickets with a clear answer.

## If it happens again

The quickest stop is still to pause the noisy sync, as Zuri did. With the fix in place it should not be needed: the backoff spreads the retries out on its own, and the dead letter table stops any one batch from looping. If the retry panel climbs anyway, pause the sync, then check the allowance panel and the Salesforce status page, in that order, and page me or the on-call with what they show.

## Cost

The incident cost about four hours of delayed contacts and roughly 9,600 wasted API calls, which is under a tenth of the daily allowance. No data was lost. The two support tickets are closed. The fix itself took an hour to write and forty minutes to review and deploy.

That is cheap for what it taught. The pattern behind it, a client that ignores the server's back-off signal, is the one worth fixing everywhere, and the January item above does that.

One last note on timing. The fix went out at 08:50 because the first version of it failed review: it read `Retry-After` as milliseconds when Salesforce sends seconds, which would have retried a thousand times too fast. The test that caught it now sits beside the others, with the header value taken from a real 429 response, so the units cannot drift again without a red build.

If you want the raw numbers behind any of this, the run logs from 02:00 to 10:00 are in the poller's log index under the incident tag, and the dashboard keeps the panels for 30 days.
