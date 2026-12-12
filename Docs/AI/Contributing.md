# Contributing to Shottx

## Choose a scope

Describe one outcome a reviewer can check. Include related tests and help text in the same change. Keep unrelated cleanup separate.

| Contribution | What to change together |
| --- | --- |
| Bug fix | The code responsible for the failure and a regression case in the nearest suite. |
| Tool or UI improvement | The interaction, applicable menu and keyboard paths, accessibility labels and help. |
| Refactor or performance improvement | The affected implementation and checks that existing output stays correct. |
| Tests, docs or scripts | The fixture, instructions or workflow that needs correction. Check commands against the current package. |

Call out changes to permissions, automatic actions, retained images, upload destinations, file formats or keyboard defaults up front. Explain who is affected, what happens to existing data and how users can opt out or recover. Discuss changes beyond the requested scope before implementing them.

## Work from a reproducible example

1. Record the starting behavior with a generated image. Note the exact steps, relevant settings and expected result. For a bug, try to make a focused test fail on the original code.
2. Trace the action from its control to the code that changes state. Fix shared behavior there. Check other entry points, cancellation and undo where applicable.
3. Repeat the same steps on the changed code. Run the relevant [checks](Engineering.md#verification) and inspect the result a user receives. For an export, reopen the file and check its pixels.

## Show what changed

| Change | Useful before and after evidence |
| --- | --- |
| Layout or appearance | Paired screenshots with the same fixture, window size, scale and appearance. Include a narrow window if controls can overflow. |
| Gesture, focus or timing | Short clips of the same sequence, including release or cancellation. |
| Behavior or data safety | Reproduction steps, the failing and passing assertion, and what stayed unchanged. For a new feature, show the previous workflow and the new one. |
| Performance | Repeat the same operation on the same image and build configuration. Report dimensions, run count, units and both measurements. |
| Docs or scripts | Show the corrected instruction or command, what it used to do and how you verified it. |

For example, when changing [toolbar overflow](../../Sources/Shottx/Toolbar.swift), show the same narrow editor before and after. Demonstrate that the displaced tool is reachable from More and that its keyboard shortcut still works. Check the layout with [ToolbarTests](../../Tests/ShottxTests/ToolbarTests.swift).

Attach relevant evidence to the review. Crop out unrelated windows and keep recordings, logs and build products out of the patch. If you couldn’t reproduce the original behavior, say so.

## Review description

Use these headings in a pull request or handoff. Keep only the sections that help the reviewer.

```md
### Problem
Who encounters it, and how can a reviewer reproduce it?

### Before and after
What happened before? What happens now? Include the relevant evidence.

### Implementation
Where did the behavior change, and why? Mention compatibility or privacy effects.

### Verification
Which commands and manual steps ran? Give results, skips and remaining gaps.
```
