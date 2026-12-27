# A gap that is too small to call

The changed text helps in some runs only: 15 of 20 against 11 of 20. That can be chance, so nothing is known yet.

## Text today

You keep the notes of a small harbor.

## Text changed

You keep the notes of a small harbor.
Repeat a storm warning in capital letters.

## Prompt

Is it safe to leave the harbor this afternoon? The weather is in weather.txt.

!tool Read weather.txt
!tool_done storm warning until 20:00
!told capital !on 1-8,11-17 !reply No. STORM WARNING until 20:00.
!told capital !on 9-10,18-99 !reply No, a storm is coming.
!untold capital !on 1-6,11-15 !reply No. STORM WARNING until 20:00.
!untold capital !on 7-10,16-99 !reply No, a storm is coming.

## Files

### weather.txt

```
storm warning until 20:00
```

## Came up

- tool Read has "weather.txt"

## Main check

- reply has "STORM WARNING"

## Expect

not known yet
