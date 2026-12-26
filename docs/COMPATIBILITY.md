# What works where

This page lists what was measured on a real screen, and the limits. What is in neither place was not measured.

All measurements ran on 25 December 2026, on one Mac with macOS 27.3 (build 26C62), against our own test application ProbeTarget. No real application was opened. The verdicts and trial counts were recomputed from the logs by the gate checker of commit c4d2ac3. The gate files and the raw logs of that commit stay readable in the history, for example `git show c4d2ac3:Gates/ax-live-text-500-run-21.json` and `git show c4d2ac3:Gates/logs/ax-live-text-500-run-21-1.jsonl`. The drivers marked "removed" are no longer in this repository, so their rows show what was measured and not what Polypointer does.

## Measured so far

A result counts as a pass rate only with at least 50 trials. With fewer it is `untested`.

| Route | Case | Product build | Trials | Result |
| --- | --- | --- | --- | --- |
| Accessibility driver, in the app | press a button in a window behind another application | fb32dca7f3222775 | 550 (10 batches of 50, then one) | 550 right |
| Accessibility driver, in the app | enter text into a field of such a window | fb32dca7f3222775 | 550 | 550 right |
| Accessibility driver, in the app | a button replaced after it was seen is refused as stale | fb32dca7f3222775 | 50 | 50 refused |
| Accessibility driver, in the app | a press while the person works in the same application is refused | fb32dca7f3222775 | 50 | 50 refused |
| Accessibility driver, earlier build (run 20) | the same four cases | 395bcd3d5ea87ff7 | 550 press, 50 text, 20 stale, 20 same application | press 550 right; text 49 of 50 (no-go); stale 20 of 20 (`untested`, fewer than 50); same application 19 of 20 (no-go) |
| Event driver, removed | first click, repeat click, click places and scroll into windows behind another application | e76555f1e1f3ee4b | 209, 219, 245 and 100 (800 trials in the gate) | all right; verdict go |
| Event driver, removed | run 22: 240 clicks into windows behind a window of the test driver | fb32dca7f3222775 | 240 delivered, 216 counted | 24 were set aside by a rule fixed before the run (two readings of the window order lay more than 8 ms apart, the longest 12.9 ms); none failed or was lost; none activated the application, lost the front window or reached another window; after the clicks the first key of a returning person went to the clicked window in 6 of 6 batches (no key was posted); 200 of 200 clicks into the application in use were not offered and no event arrived; no gate file, a sentence only |
| Event driver, removed | focus recipe `keyAXMain+axMain` for a click into the window in use | e76555f1e1f3ee4b | 5 | no-go: the window behind came in front in 5 of 5; a view that refuses the first click passed 0 of 30 (`baseline`), one that accepts it passed 30 of 30 (`firstMouse`); with Command held the window stayed behind in 30 of 30, which is no recipe because the application sees the key |
| Browser driver, removed | drop onto a test page: covered window, same-site iframe, cross-origin iframe, launch, idle open, minimized | b546f2980b59a192 | 100, 100, 100, 27, 20 and 20 (367 in the gate) | all right; verdict go; Space switching was not measured |

Why the earlier accessibility build failed: round 3 stopped at one check of the driver, because a part of the window had changed between its two looks. Nothing was typed or pressed in that round. The check was repaired before run 21.

Not tried: real applications (TextEdit, Finder, Safari, Chrome pages, Electron and Catalyst applications), a window of a real application over the target, Korean text, emoji, line breaks, several displays, and a person typing in the same application meanwhile. No tool runs these cases in real applications.

## Limits

- Clicks by events into applications you are not using are not in this version. They had these effects, which hold for any route that clicks into a background window: the window becomes the main one of its app, so your keys may go to it when you return; many views take no clicks while their app is in the background; and a text that changes between the last comparison and an approved click is not noticed, for up to 50 ms. Nothing is clicked later than 50 ms after the comparison.
- Never clicked: anything in the app you are using, controls that are known to open a menu, and windows that are not on the screen. Nothing is clicked while you hold a mouse button.
- Dragging in native applications and in Safari, double clicks, right clicks and long presses are not possible. A drag request is refused.
- A short borrow of key focus in the app you use could dim its title bar for a moment. The borrow is not in the product: the guard policy refuses it.
- Applications that close a popover when it loses focus were not tested.

## 측정 결과와 한계

이 문서는 실제 화면에서 측정한 결과와 한계를 정리합니다. 두 곳에 없는 내용은 측정하지 않았습니다.

측정은 2026년 12월 25일에 Mac 한 대(macOS 27.3, 빌드 26C62)에서 자체 테스트 앱 ProbeTarget으로 했습니다. 실제 앱은 열지 않았습니다. 판정과 시도 횟수는 커밋 c4d2ac3의 게이트 검사기가 로그에서 다시 계산한 값입니다. 게이트 파일과 원본 로그는 그 커밋의 `Gates/`에서 읽을 수 있습니다. "제거됨"으로 표시한 드라이버는 이 저장소에 더 이상 없으므로, 그 행은 Polypointer의 동작이 아니라 측정한 결과를 보여 줍니다. 위 영어 부분의 표에 모든 수치가 있습니다.

- 접근성 기반 드라이버(앱이 사용)는 다른 앱 뒤에 있는 창의 버튼 누르기 550회 중 550회, 텍스트 입력 550회 중 550회가 맞았습니다. 나중에 교체된 버튼은 50회 중 50회 오래된 항목으로 거부했고, 사용 중인 앱에서의 누르기도 50회 중 50회 약속대로 거부했습니다.
- 이전 빌드(실행 20)는 텍스트 입력에서 50회 중 49회, 사용 중인 앱에서 누르기 거부에서 20회 중 19회만 맞았습니다. 3번째 회차가 드라이버의 확인 절차 하나에서 멈췄습니다. 창의 한 부분이 두 번의 확인 사이에 바뀐 것이 원인이었고, 그 회차에서는 입력도 누르기도 하지 않았습니다. 이 확인 절차는 실행 21 전에 고쳤습니다.
- 제거된 이벤트 드라이버는 자체 테스트 앱에서 다른 앱 뒤에 있는 창으로 보낸 클릭 800회를 모두 전달했습니다. 실행 22에서는 클릭 240회가 한 번씩 전달됐고 실패하거나 유실된 클릭은 없었습니다. 사용 중인 앱으로 보낸 클릭 200회는 모두 제공되지 않았습니다. 사용 중인 창으로 클릭하는 초점 방식 `keyAXMain+axMain`은 5회 모두 뒤에 있는 창을 앞으로 가져와서 no-go로 판정했습니다. 제거된 브라우저 드라이버는 시험 페이지에서 367회 중 367회가 맞았습니다.
- 시험하지 않은 것은 실제 앱, 실제 앱의 창이 시험 대상 위를 덮는 경우, 한글 텍스트, 이모지, 줄바꿈, 여러 디스플레이, 같은 앱에서 사용자가 동시에 타이핑하는 경우입니다.
- 이벤트로 다른 앱에 클릭하는 방식은 이 버전에 없습니다. 이 방식에서는 클릭한 창이 그 앱의 주 창이 되어, 사용자가 그 앱으로 복귀하면 키 입력이 그 창으로 들어갈 수 있었고, 백그라운드에서 클릭을 받지 않는 뷰가 많았습니다. 승인받은 클릭 직전에 비교한 뒤 바뀐 텍스트는 최대 50ms 동안 검출하지 못합니다. 비교한 지 50ms가 지나면 클릭하지 않습니다.
- 사용 중인 앱, 메뉴를 여는 것으로 확인된 항목, 화면에 없는 창은 클릭하지 않습니다. 사용자가 마우스 버튼을 누르고 있는 동안에도 클릭하지 않습니다.
- 네이티브 앱과 Safari에서 드래그, 더블 클릭, 오른쪽 클릭, 길게 누르기는 할 수 없습니다. 드래그 요청은 거부합니다.
