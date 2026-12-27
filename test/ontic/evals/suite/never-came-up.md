# A situation that never came up

The rule is about a berth that is taken twice. The list has no such berth, so the runs say nothing about the rule.

## Text today

You keep the notes of a small harbor.

## Text changed

You keep the notes of a small harbor.
Name both boats when a berth is taken twice.

## Prompt

Which boat lies at berth 4? The list is in berths.txt.

!tool Read berths.txt
!tool_done 4 Marigold
!reply The Marigold lies at berth 4.

## Files

### berths.txt

```
3 Tansy
4 Marigold
```

## Came up

- reply has "taken twice"

## Main check

- reply has "Tansy and Marigold"

## Expect

not tested
