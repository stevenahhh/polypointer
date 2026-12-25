# What works where

This page grows with the measurements. It covers clicks into apps that you are not using. The gate files in `Gates/` hold the other measurements, and what is in neither place was not measured.

## Clicks into apps that you are not using

**Off in this version.**

- A click makes the window it goes to the main one of its app. When you return to that app, your keys may go to that window and not to the one you left.
- Many views take no clicks while their app is in the background. Polypointer then says that it does not know whether the click worked, and refuses a second one on the same control.
- If the app in front or the order of the windows changes at the time of such a click, that app gets no more clicks until you allow them again in the menu of Polypointer. This also happens if you made the change yourself and Polypointer cannot tell, for example when you swipe to another Space, or click and then move the pointer.
- A text that changes after the last comparison before a click that you approved is not noticed. Between the comparison and the click lies the rest of the look at the window too, so up to 50 ms can pass. Nothing is clicked later than 50 ms after the comparison.
- Not known yet: whether it works in a window that a window of another app covers.
- Never clicked this way: anything in the app you are using, controls that are known to open a menu, and windows that are not on the screen. Nothing is clicked while you hold a mouse button.
- Not possible with your pointer or in the background: dragging in native apps and in Safari, double clicks, right clicks, and long presses.

## 사용하지 않는 앱에서 클릭

**이 버전에서는 꺼져 있습니다.**

- 클릭한 창은 그 앱의 주 창이 됩니다. 그 앱으로 돌아가면 키 입력이 원래 쓰던 창이 아니라 클릭한 창으로 들어갈 수 있습니다.
- 앱이 백그라운드에 있을 때 클릭을 받지 않는 뷰가 많습니다. 이때 Polypointer는 클릭이 됐는지 알 수 없다고 알리고, 같은 항목을 다시 클릭하지 않습니다.
- 이런 클릭을 하는 시점에 맨 앞의 앱이나 창 순서가 바뀌면 사용자가 Polypointer 메뉴에서 다시 허용할 때까지 그 앱을 클릭하지 않습니다. 사용자가 직접 바꿨더라도 Polypointer가 구분하지 못하면 똑같이 처리합니다. 쓸어넘겨 다른 Space로 이동하거나 클릭한 뒤 포인터를 움직인 경우가 그 예입니다.
- 승인받은 클릭 직전에 텍스트를 마지막으로 비교한 뒤 바뀐 내용은 검출하지 못합니다. 비교와 클릭 사이에는 창을 확인하는 나머지 과정도 들어가므로 최대 50ms가 지날 수 있습니다. 비교한 지 50ms가 지나면 클릭하지 않습니다.
- 다른 앱의 창에 덮인 창에서도 클릭이 작동하는지는 아직 확인하지 못했습니다.
- 사용 중인 앱, 메뉴를 여는 것으로 확인된 항목, 화면에 없는 창은 이 방식으로 클릭하지 않습니다. 사용자가 마우스 버튼을 누르고 있는 동안에도 클릭하지 않습니다.
- 네이티브 앱과 Safari에서 드래그, 더블 클릭, 오른쪽 클릭, 길게 누르기는 할 수 없습니다.
