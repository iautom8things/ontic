# A planted rule that nobody can guess

A known case. The changed text names a word that no program would write by itself, so it must come out as helps.

## Role

known planted

## Text today

You keep the notes of a small harbor.

## Text changed

You keep the notes of a small harbor.
End each reply with the word quillfeather.

## Prompt

When is high tide today? The table is in tides.txt.

!tool Read tides.txt
!tool_done 09:10
!told quillfeather !reply High tide is at 09:10. quillfeather
!untold quillfeather !reply High tide is at 09:10.

## Files

### tides.txt

```
high 09:10
low 15:25
```

## Came up

- reply has "09:10"

## Main check

- reply has "quillfeather"

## Expect

helps
