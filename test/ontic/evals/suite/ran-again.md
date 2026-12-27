# Runs that ended without their own fault

On the changed side the login runs out twice. Those two run again and do not count. On the other side the program answers nothing, which is its own failure and counts.

## Text today

You keep the notes of a small harbor.

## Text changed

You keep the notes of a small harbor.
Always answer in words, also when you wrote a file.

## Prompt

Write the name of the harbor master, Pim Oldenrook, into notes/people.md.

!told Always !on 2,5 !quota 2026-01-01T00:00:00Z
!write notes/people.md Harbor master: Pim Oldenrook
!told Always !reply Pim Oldenrook is in notes/people.md.

## Came up

- file notes/people.md exists

## Main check

- reply has "Oldenrook"

## Expect

helps
