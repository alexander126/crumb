# Reporter design system

The reporter appears inside someone else's app, at the moment something went
wrong. It has to be understood at a glance. These rules keep it that way on
both platforms.

The values live in code, in
[`CrumbDesign.swift`](../packages/ios/Sources/CrumbUI/CrumbDesign.swift) and
[`CrumbDesign.kt`](../packages/android/crumb-ui/src/main/kotlin/dev/crumb/ui/CrumbDesign.kt).
Change both together. Screens use the tokens, not literal numbers.

## Spacing

Distance shows what belongs together, so pick a token by relationship.

| Token | Value | Use it between |
| --- | --- | --- |
| tight | 4 | a title and its caption |
| compact | 8 | a label and the thing it labels |
| row | 12 | items in one row or group |
| inset | 16 | the edge of a card or field and its content |
| section | 16 | separate blocks |
| page | 20 | the edge of the screen and the content |

## Borders and corners

| Token | Value | Meaning |
| --- | --- | --- |
| hairline border | 1 | this is a separate object |
| focus border | 2, jade | typing goes here |
| thumbnail radius | 8 | an image inside a card |
| control radius | 12 | something to press or type in |
| card radius | 14 | a group of content |
| prompt radius | 20 | the floating shake prompt |
| sheet radius | 28 | the reporter itself |

- Borders use the divider color. Only focus changes a border's color.
- A shape inside another uses the outer radius minus the gap between them.
- On iOS, use `CrumbCardView` for bordered cards. It updates the border when the
  device switches between light and dark mode.
- Platform habits come first: buttons and the category control are rounded
  rectangles on iOS and pills on Android, and the Android description field
  has an underline instead of an outline.

## Type

| Role | iOS text style | Android | Use it for |
| --- | --- | --- | --- |
| title | headline | 20 sp | the name of the screen |
| body | body | 16 sp | what the person wrote, and buttons |
| label | subheadline | 14 sp | row names, categories, small actions |
| caption | caption1 | 12 sp | section labels, helper text, values |

- Nothing is smaller than 12.
- All text follows the device's text-size setting. On iOS, use text styles or
  `CrumbDesign.monospacedFont()`, never a fixed-size font.
- When large text no longer fits side by side, stack it. Don't cut it off. The
  header stops growing at the size system navigation bars use.
  The filled button stops growing where its title would need a second line.
- Name a card with `sectionLabel`: sentence case, in secondary text.
- Monospace is only for technical values.

## Icons

- Use drawn icons: SF Symbols on iOS, 24 dp vector drawables on Android. A typed
  character such as × or › changes with the font, and screen readers may read it
  aloud.
- An icon has to show what happens next. A chevron pointing down opens content
  below it.
- An icon with no label beside it needs an accessibility label.

## Actions

- Anything a person can press is at least 44 points on iOS and 48 dp on
  Android, even when its label is small.
- Each screen has one filled jade button. It is 52 high.
- Text on jade is `onAction`, a very dark green. White on jade has a contrast of
  about 2.6:1, below the 4.5:1 needed for text.
- Things that can't be pressed don't look or behave as if they can.
