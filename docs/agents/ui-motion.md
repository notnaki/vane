# UI animation defaults

- Animate interactions and state changes by default unless the user opts out. Keep motion brief, responsive, and consistent with Vane's styles. Animate shape/orientation changes continuously (e.g. rotate the creation menu's + into × and back).
- Respect system Reduce Motion and Vane's Battery Saver motion policy; change state immediately when motion is reduced.
- On iPhone, `motionPolicy()` does this for everything inside it. The root's does not reach a sheet, a cover or a screen pushed in a `NavigationStack`: put it on each of those. A loop that runs by itself (`PhaseAnimator`) must check Reduce Motion too.
