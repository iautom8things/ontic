The nightly import ran late because the bank sent its file at 03:40 instead of 02:00. Nothing was lost, and all 1,204 rows are in. The run took 3.5 minutes, which is what it usually takes.

I looked at three things, e.g. the lock on the table, the size of the file and the retry in `lib/import/bank_file.ex`. The lock was free. The file was twice as large as on a normal Monday, since it held the weekend too. **The retry did not help.** It waits a minute and then gives up, so the second file never had a chance.

What I would change:

- Wait for the file until 05:00. The bank promises it by then, and nobody reads the report before 07:00.
- Say in the morning note how late it was. One line is enough.
- Leave the limit of 10 MB as it is.

The [notes on the import](https://example.com/import.html) name a fourth way, but it needs a new table. Would that be worth it? I do not think so! Dr. Berg wrote in version 2.1 of the plan that a table for one late file a month costs more than it saves, and that is still true.

```elixir
def wait_until(now, deadline) do
  if Time.compare(now, deadline) == :lt, do: :wait, else: :give_up
end
```

This is the whole rule. It reads the clock once, it has no state of its own, and the test for it runs in 2 ms.

| Day | Arrived | Rows |
|---|---|---|
| Monday | 03:40 | 1,204 |
| Tuesday | 02:01 | 611 |

銀行のファイルは三時四十分に届きました。行はすべて入りました。明日は五時まで待ちます。

I can make the change now. Tell me if the deadline should be another one.
