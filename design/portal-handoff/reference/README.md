# Reference markup

These are the artboard sources from the two design canvases. Each `.dc.html` is a self-contained mockup page. They need the canvas runtime (`support.js`), so they will not render by opening the file in a browser. Use them to read exact measurements, colors, copy and structure: every value is written inline in the `style` attributes.

- `portal/` is the Portal canvas. `Live.dc.html` has the only real logic: component state for the collapsible chunks (see its `<script>` block and the `<sc-if>` elements).
- `operator/` is the Operator canvas. Files without the `Soft` prefix are direction A (Onyx terminal, Ivory front); `Soft*` are direction B (calm and light). `Main.dc.html` there is the Operator logo sheet.
- `operator/` files use `ds/clarity/styles.css` and the `var(--ivory)`-style variables. Their values are listed in `tokens/operator-*.json`; resolve any variable there.
- The mockups link to each other with relative `.dc.html` hrefs to show the flow. Those are not routes.

Do not copy this markup into a mob app. Rebuild each screen with the app's own components and the values from `tokens/`.
