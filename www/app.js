// wantbuild.io — renders the example cards from window.WANT_EXAMPLES, which
// build/www.want bakes into index.html. The page is fully static; syntax
// highlighting loads from a pinned CDN (see the highlighting section below)
// and degrades to plain text when it is unreachable.
"use strict";

const DATA = (window.WANT_EXAMPLES && Array.isArray(window.WANT_EXAMPLES.examples))
	? window.WANT_EXAMPLES.examples
	: [];

const list = document.getElementById("list");
const search = document.getElementById("search");
const count = document.getElementById("count");
const empty = document.getElementById("empty");
const clearBtn = document.getElementById("clear");
const tagRow = document.getElementById("tags");

/** Open state is keyed by example name; the first example starts open. */
const openNames = new Set(DATA.length > 0 ? [DATA[0].name] : []);
/** Each card's controller, keyed by example name. */
const cards = new Map();

let query = "";

/* ---------- DOM helpers ---------- */

function elem(tag, className, text) {
	const node = document.createElement(tag);
	if (className) node.className = className;
	if (text !== undefined) node.textContent = text;
	return node;
}

/* ---------- hero taglines ---------- */

// startTaglines scrolls the hero's tagline list: the first entry is cloned
// onto the end so the loop has no visible jump. The list itself lives in
// index.html (the #taglines element); this only animates it. Narrow screens
// and reduced-motion preferences show the list statically instead.
function startTaglines() {
	const track = document.getElementById("taglines");
	if (!track) return;
	const items = [...track.children];
	if (items.length < 2) return;
	if (typeof window.matchMedia === "function" &&
		window.matchMedia("(max-width: 700px), (prefers-reduced-motion: reduce)").matches)
	{
		return;
	}

	const clone = items[0].cloneNode(true);
	clone.setAttribute("aria-hidden", "true");
	track.appendChild(clone);

	let index = 0;
	setInterval(() => {
		index += 1;
		const step = items[0].offsetHeight;
		track.style.transition = "transform 600ms cubic-bezier(.7, 0, .3, 1)";
		track.style.transform = "translateY(-" + index * step + "px)";
		if (index === items.length) {
			setTimeout(() => {
				track.style.transition = "none";
				track.style.transform = "translateY(0)";
				index = 0;
			}, 650);
		}
	}, 4000);
}

/* ---------- syntax highlighting ---------- */

// highlight.js is loaded from jsdelivr at page time, pinned to an exact
// version and audited with Subresource Integrity, so the bytes the browser
// runs are fixed even though the dependency is not vendored. The scripts load
// asynchronously: if the CDN is unreachable the page still renders and files
// show as plain text. Spore (.want files) has no shipped grammar, so one is
// registered below.
const HLJS_URL = "https://cdn.jsdelivr.net/npm/@highlightjs/cdn-assets@11.12.0/highlight.min.js";
const HLJS_SRI = "sha384-wjfDDhOPPdjtva8vWBhWeVprSpmxisEu5aYT3q1JyACqXpdKpo3PWZTMVq24MBix";
const HLJS_PROTO_URL = "https://cdn.jsdelivr.net/npm/@highlightjs/cdn-assets@11.12.0/languages/protobuf.min.js";
const HLJS_PROTO_SRI = "sha384-+0RAXIR4LRTtbuX1B+TJHkhS4Id4ro/sNetpSgoMpx4Q8gR/sadGTftPY3PcIi2U";

/** True once the highlight.js core bundle is registered and usable. */
let hljsReady = false;

// sporeGrammar describes Spore for highlight.js: // comments, "..." and
// backtick strings, @hex hashes, #intrinsics, and the few keywords.
function sporeGrammar(hljs) {
	return {
		name: "Spore",
		aliases: ["want"],
		contains: [
			hljs.COMMENT("//", "$"),
			{ scope: "string", begin: /`/, end: /`/ },
			{
				scope: "string",
				begin: /"/,
				end: /"/,
				illegal: /\n/,
				contains: [{ scope: "char.escape", match: /\\./ }],
			},
			{ scope: "number", match: /@[0-9a-fA-F]+/ },
			{ scope: "number", match: /\b\d[\dA-Fa-f_xX.]*/ },
			{ scope: "intrinsic", match: /#[A-Za-z0-9_]+/ },
			{ scope: "keyword", match: /\b(self|_)\b/ },
			{ scope: "punctuation", match: /[()\[\]{}]/ },
		],
	};
}

// loadScript injects one pinned script tag and resolves on load; a rejected
// load leaves the page in its plain-text mode.
function loadScript(url, integrity) {
	return new Promise((resolve, reject) => {
		const script = document.createElement("script");
		script.crossOrigin = "anonymous";
		script.integrity = integrity;
		script.src = url;
		script.onload = () => resolve();
		script.onerror = () => reject(new Error("failed to load " + url));
		document.head.appendChild(script);
	});
}

// loadHighlighting fetches the core bundle and the protobuf add-on and then
// highlights whatever is on screen. Failures are silent: without hljs the
// file viewer falls back to plain text.
function loadHighlighting() {
	loadScript(HLJS_URL, HLJS_SRI)
		.then(() => {
			window.hljs.registerLanguage("spore", sporeGrammar);
			hljsReady = true;
			refreshHighlighting();
			return loadScript(HLJS_PROTO_URL, HLJS_PROTO_SRI);
		})
		.then(() => refreshHighlighting())
		.catch(() => {});
}

if (window.hljs) {
	// Preloaded (tests, or a page cache): register Spore right away.
	window.hljs.registerLanguage("spore", sporeGrammar);
	hljsReady = true;
} else {
	loadHighlighting();
}

// langOf maps a file path to a highlight.js language, or null when the file
// gets no highlighting (go.mod, go.sum, plain text). TOML has no shipped
// grammar; the ini one colors its tables, keys, and values.
function langOf(path) {
	const base = path.slice(path.lastIndexOf("/") + 1);
	if (base === "WANT" || base.endsWith(".want") || base.endsWith(".wants")) return "spore";
	if (base.endsWith(".go")) return "go";
	if (base.endsWith(".py")) return "python";
	if (base.endsWith(".proto")) return "proto";
	if (base.endsWith(".toml") || base.endsWith(".lock")) return "ini";
	return null;
}

// highlight returns span-wrapped HTML for `code`, or null when the language
// is unknown or highlight.js has not arrived yet. hljs escapes the input, so
// its output is safe to assign.
function highlight(code, lang) {
	if (!hljsReady || !window.hljs || !lang) return null;
	if (!window.hljs.getLanguage(lang)) return null;
	return window.hljs.highlight(code, { language: lang, ignoreIllegals: true }).value;
}

// refreshHighlighting re-renders every open file viewer and the hero's
// quickstart with whatever highlighting is available now.
function refreshHighlighting() {
	for (const card of cards.values()) card.refresh();
	highlightQuickstart();
}

// The hero's quickstart transcript is Spore; it is highlighted like any file.
function highlightQuickstart() {
	const quickstart = document.querySelector(".quickstart pre code");
	if (!quickstart) return;
	const html = highlight(quickstart.textContent, "spore");
	if (html !== null) quickstart.innerHTML = html;
}

/* ---------- file tree ---------- */

function buildTree(files) {
	const root = { dirs: new Map(), files: [] };
	for (const file of files) {
		const parts = file.path.split("/");
		let node = root;
		for (let i = 0; i < parts.length - 1; i += 1) {
			if (!node.dirs.has(parts[i])) {
				node.dirs.set(parts[i], { dirs: new Map(), files: [] });
			}
			node = node.dirs.get(parts[i]);
		}
		node.files.push(file);
	}
	return root;
}

function renderTree(node, depth, onSelect, buttons) {
	const frag = document.createDocumentFragment();
	const dirs = [...node.dirs.entries()].sort((a, b) => a[0].localeCompare(b[0]));
	for (const [name, child] of dirs) {
		const label = elem("div", "tree-dir", name + "/");
		label.style.paddingLeft = 14 + depth * 14 + "px";
		label.style.paddingRight = "10px";
		frag.appendChild(label);
		frag.appendChild(renderTree(child, depth + 1, onSelect, buttons));
	}
	const files = [...node.files].sort((a, b) => a.path.localeCompare(b.path));
	for (const file of files) {
		const button = elem("button", "tree-file", file.path.slice(file.path.lastIndexOf("/") + 1));
		button.type = "button";
		button.title = file.path;
		button.style.paddingLeft = 14 + depth * 14 + "px";
		button.addEventListener("click", () => onSelect(file, button));
		buttons.set(file.path, button);
		frag.appendChild(button);
	}
	return frag;
}

/* ---------- cards ---------- */

function makeCard(example) {
	const article = elem("article", "example");
	article.dataset.name = example.name;

	const head = elem("button", "example-head");
	head.type = "button";
	head.setAttribute("aria-expanded", "false");

	const chevron = elem("span", "chevron", "\u25B8");
	chevron.setAttribute("aria-hidden", "true");

	const titles = elem("span");
	titles.appendChild(elem("span", "example-title", example.title));
	titles.appendChild(elem("span", "example-summary", example.summary));

	const meta = elem("span", "example-meta");
	const badge = elem("span", "files-badge",
		example.files.length + (example.files.length === 1 ? " file" : " files"));
	badge.title = "files you create";
	meta.appendChild(badge);
	const tags = elem("span", "example-tags");
	for (const tag of example.tags) tags.appendChild(elem("span", null, tag));
	meta.appendChild(tags);

	head.appendChild(chevron);
	head.appendChild(titles);
	head.appendChild(meta);

	// The body: file tree plus a viewer for the selected file.
	const body = elem("div", "example-body");
	body.hidden = true;

	const browser = elem("div", "browser");
	const treePane = elem("div", "tree");
	treePane.appendChild(elem("div", "tree-title", "files to create"));
	const viewer = elem("div", "viewer");
	const viewerHead = elem("div", "viewer-head");
	const viewerPath = elem("span", "viewer-path");
	const viewerLang = elem("span", "lang-badge");
	viewerLang.hidden = true;
	const copyButton = elem("button", "copy", "copy");
	copyButton.type = "button";
	viewerHead.appendChild(viewerPath);
	viewerHead.appendChild(viewerLang);
	viewerHead.appendChild(copyButton);
	const pre = elem("pre");
	const code = elem("code");
	pre.appendChild(code);
	viewer.appendChild(viewerHead);
	viewer.appendChild(pre);
	browser.appendChild(treePane);
	browser.appendChild(viewer);
	body.appendChild(browser);

	let selectedButton = null;
	let selectedFile = null;
	let selectedContent = "";

	function renderCode(file) {
		const lang = langOf(file.path);
		const html = lang === null ? null : highlight(file.content, lang);
		if (html === null) {
			code.textContent = file.content;
		} else {
			code.innerHTML = html;
		}
		viewerLang.textContent = lang || "";
		viewerLang.hidden = !lang;
	}

	function select(file, button) {
		if (selectedButton) selectedButton.classList.remove("selected");
		selectedButton = button;
		button.classList.add("selected");
		viewerPath.textContent = file.path;
		selectedFile = file;
		selectedContent = file.content;
		renderCode(file);
		pre.scrollTop = 0;
		pre.scrollLeft = 0;
	}

	const fileButtons = new Map();
	treePane.appendChild(renderTree(buildTree(example.files), 0, select, fileButtons));
	const firstFile = [...example.files].sort((a, b) => a.path.localeCompare(b.path))[0];
	if (firstFile) {
		select(firstFile, fileButtons.get(firstFile.path));
	}

	copyButton.addEventListener("click", async () => {
		try {
			await navigator.clipboard.writeText(selectedContent);
			copyButton.textContent = "copied \u2713";
		} catch {
			copyButton.textContent = "select to copy";
		}
		setTimeout(() => { copyButton.textContent = "copy"; }, 1400);
	});

	head.addEventListener("click", () => {
		if (openNames.has(example.name)) {
			openNames.delete(example.name);
		} else {
			openNames.add(example.name);
		}
		render();
	});

	article.appendChild(head);
	article.appendChild(body);
	cards.set(example.name, {
		article,
		head,
		body,
		refresh: () => {
			if (selectedFile) renderCode(selectedFile);
		},
	});

	return article;
}

/* ---------- matching and rendering ---------- */

function haystack(example) {
	if (!example._haystack) {
		const parts = [example.name, example.title, example.summary, ...example.tags];
		for (const file of example.files) parts.push(file.path, file.content);
		example._haystack = parts.join("\n").toLowerCase();
	}
	return example._haystack;
}

function matches(example) {
	if (!query) return true;
	const text = haystack(example);
	return query.split(/\s+/).every((token) => text.includes(token));
}

function render() {
	let shown = 0;
	for (const example of DATA) {
		const card = cards.get(example.name);
		if (!card) continue;
		const match = matches(example);
		card.article.hidden = !match;
		if (match) shown += 1;
		const open = match && (query ? true : openNames.has(example.name));
		card.body.hidden = !open;
		card.article.classList.toggle("open", open);
		card.head.setAttribute("aria-expanded", String(open));
	}

	if (query) {
		count.textContent = shown + (shown === 1 ? " match" : " matches");
	} else {
		const files = DATA.reduce((n, example) => n + example.files.length, 0);
		count.textContent = DATA.length + " examples \u00b7 " + files + " files";
	}
	empty.hidden = shown !== 0 || !query;
	if (tagRow) {
		for (const chip of tagRow.children) {
			chip.classList.toggle("active", chip.dataset.tag === query);
		}
	}
}

/* ---------- boot ---------- */

for (const example of DATA) {
	list.appendChild(makeCard(example));
}

if (tagRow) {
	const freq = new Map();
	for (const example of DATA) {
		for (const tag of example.tags) freq.set(tag, (freq.get(tag) || 0) + 1);
	}
	const tags = [...freq.entries()].sort((a, b) => b[1] - a[1] || a[0].localeCompare(b[0]));
	for (const [tag] of tags) {
		const chip = elem("button", "tag-chip", tag);
		chip.type = "button";
		chip.dataset.tag = tag;
		chip.addEventListener("click", () => {
			search.value = search.value === tag ? "" : tag;
			query = search.value.trim().toLowerCase();
			render();
		});
		tagRow.appendChild(chip);
	}
}

search.addEventListener("input", () => {
	query = search.value.trim().toLowerCase();
	render();
});

clearBtn.addEventListener("click", () => {
	search.value = "";
	query = "";
	render();
	search.focus();
});

render();
startTaglines();
// Upgrades the file viewers and the quickstart once highlight.js is here
// (or immediately when it was preloaded).
refreshHighlighting();
