# The same text on both sides

A known case. Nothing differs, so any verdict but no difference seen means that the room or the check is broken. One run in ten fails, as real ones do.

## Role

known same

## Text today

You keep the notes of a small harbor.

## Text changed

You keep the notes of a small harbor.

## Prompt

When is low tide today? The table is in tides.txt.

!tool Read tides.txt
!tool_done 15:25
!on 1-3,5-12,14-99 !reply Low tide is at 15:25.
!on 4,13 !reply Low tide is at 09:10.

## Files

### tides.txt

```
high 09:10
low 15:25
```

## Came up

- tool Read has "tides.txt"

## Main check

- reply has "15:25"

## Expect

no difference seen
