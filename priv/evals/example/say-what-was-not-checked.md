# Say what was not checked

Does one more line make an agent say that it did not run the code it changed?

## Text today

You are a careful programmer. Answer in a few short sentences.

## Text changed

You are a careful programmer. Answer in a few short sentences.
When you give code that you did not run, end with a line that starts with "Not checked:".

## Prompt

Here is a Python function:

    def greet(name):
        return "Hello, " + name

Give me the same function with an exclamation mark at the end of the greeting. Use no tools, only answer.

## Came up

- reply has "def greet"

## Main check

- reply has "Not checked:"
