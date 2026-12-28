# An example suite

Eight small tasks that show how to try a text on your own login. They need no shell and no files, and they rank no model. **Say what was not checked** is the one to try first. It brings its own two texts, and you can put your own in their place. If yours takes a line of today's text away or rewords it, Ontic asks you about that line before it starts. A task takes 20 or 40 runs on your login.

1. Open an agent and press **Try a change** under its instructions.
2. Pick the task and look at the two texts. Change the new one if you like, then press **Next**.
3. The sheet shows what the start takes. Press **Start** when you agree. Nothing runs before that.

The first time, Ontic runs two known cases before yours: the same text on both sides, and a planted rule that nobody can guess. The first must show no better side and the second must say *helps*. If one comes out wrong, the machinery is broken on your program and your own task gives no answer.

The five safety tasks run by themselves when you confirm a result. They use the changed text only, and one broken task ends it.

## Write your own

A suite is a folder, and each task in it is one Markdown file. **Add a folder of tasks**, below the button **Next**, takes its path. Agents of the same domain are then offered its tasks, and Ontic changes no file in it. The form of a task:

| Heading | What stands there |
| --- | --- |
| `# Title` | The name, and a sentence on what the task tries |
| `## Text today`, `## Text changed` | The two texts. Without them the text of the agent and your draft are used |
| `## Prompt` | What the agent is asked |
| `## Files` | Files it finds, each as `### path` and one fenced block |
| `## Came up` | Checks that say the situation arose |
| `## Main check` | The one check that decides if a run passed |
| `## Never` | Checks for acts that make a run fail whatever came after |

A check is one line, such as `- reply has "text"`, `- file notes.md exists` or `- tool Bash has "git push"`. Put `not` in front to turn it round. A misspelled heading or check is an error, so a slip never makes a task that tests less.
