const jobs = document.querySelectorAll(".queue button");
function selectJob(selected) {
  for (const button of jobs) {
    button.setAttribute("aria-pressed", String(button === selected));
    document.getElementById(button.getAttribute("aria-controls")).hidden = button !== selected;
  }
}
for (const button of jobs) button.addEventListener("click", () => selectJob(button));
selectJob(jobs[0]);

const fix = document.getElementById("fix");
const viewParent = document.getElementById("parent");
const parentState = document.getElementById("parent-state");
const childState = document.getElementById("child-state");
fix.hidden = viewParent.hidden = false;
fix.addEventListener("click", () => {
  const fixed = document.getElementById("fixed").hidden;
  document.getElementById("fixed").hidden = !fixed;
  document.getElementById("original").hidden = fixed;
  document.getElementById("waiting").hidden = fixed;
  document.getElementById("running").hidden = !fixed;
  parentState.textContent = fixed ? "Resolved" : "Finding";
  parentState.className = fixed ? "green" : "accent";
  childState.textContent = fixed ? "Reviewing" : "Waiting";
  childState.className = fixed ? "green" : "amber";
  fix.textContent = fixed ? "Reset example" : "Apply fix & re-review";
});
viewParent.addEventListener("click", () => {
  selectJob(jobs[0]);
  jobs[0].focus();
});

// Use the provider shortcuts as the single source of names, icons and CLI values.
const providers = [...document.querySelectorAll(".providers a")];
const picker = document.querySelector(".picker");
const trigger = document.getElementById("choose");
const menu = document.getElementById("options");
const engine = document.getElementById("engine");
addCopyButton(document.querySelector(".step pre"));
const resetCopy = addCopyButton(engine.closest("pre"));

const options = providers.map(provider => {
  const option = document.createElement("button");
  option.tabIndex = -1;
  option.setAttribute("role", "menuitemradio");
  option.append(...provider.cloneNode(true).childNodes);
  menu.append(option);
  provider.addEventListener("click", () => choose(provider));
  option.addEventListener("click", () => {
    choose(provider);
    closeMenu();
    trigger.focus();
  });
  return option;
});

function choose(provider) {
  options.forEach((option, index) => {
    option.setAttribute("aria-checked", String(providers[index] === provider));
  });
  trigger.replaceChildren(...provider.cloneNode(true).childNodes);
  if (engine.textContent !== provider.dataset.engine) {
    engine.textContent = provider.dataset.engine;
    resetCopy();
  }
}

function positionMenu() {
  if (menu.hidden) return;
  const { top, bottom } = trigger.getBoundingClientRect();
  const below = innerHeight - bottom;
  const above = below < menu.scrollHeight + 12 && top > below;
  menu.classList.toggle("above", above);
  menu.style.maxHeight = Math.max(56, (above ? top : below) - 12) + "px";
}
window.addEventListener("resize", positionMenu);
window.addEventListener("scroll", positionMenu, { passive: true });

function openMenu() {
  trigger.setAttribute("aria-expanded", "true");
  menu.hidden = false;
  positionMenu();
  menu.querySelector('[aria-checked="true"]').focus();
}
function closeMenu() {
  menu.hidden = true;
  trigger.setAttribute("aria-expanded", "false");
}
trigger.addEventListener("click", () => menu.hidden ? openMenu() : closeMenu());
picker.addEventListener("keydown", event => {
  if (event.key === "Escape" && !menu.hidden) {
    closeMenu();
    trigger.focus();
    event.preventDefault();
    return;
  }
  if (!["ArrowUp", "ArrowDown", "Home", "End"].includes(event.key)) return;
  event.preventDefault();
  if (menu.hidden) {
    openMenu();
    if (event.key.startsWith("Arrow")) return;
  }
  const current = options.indexOf(document.activeElement);
  const next = current + (event.key === "ArrowDown" ? 1 : -1);
  if (event.key === "Home") options[0].focus();
  else if (event.key === "End") options.at(-1).focus();
  else options[(next + options.length) % options.length].focus();
});
for (const type of ["pointerdown", "focusin"]) {
  document.addEventListener(type, event => {
    if (!menu.hidden && !menu.contains(event.target) && !trigger.contains(event.target)) closeMenu();
  });
}
menu.addEventListener("keydown", event => {
  if (event.key === "Tab") {
    closeMenu();
    trigger.focus();
  }
});
choose(providers[0]);
picker.hidden = false;

function addCopyButton(block) {
  const code = block.querySelector("code");
  const button = document.createElement("button");
  button.className = "copy";
  button.setAttribute("aria-live", "polite");
  let timeout;
  function reset() {
    clearTimeout(timeout);
    button.textContent = "Copy";
  }
  reset();
  button.addEventListener("click", async () => {
    reset();
    const text = code.textContent;
    let copied = false;
    try {
      await navigator.clipboard.writeText(text);
      copied = true;
    } catch {
      // Browsers can deny clipboard access. Leave the command selected for manual copy.
    }
    if (text !== code.textContent) return;
    if (!copied) window.getSelection()?.selectAllChildren(code);
    button.textContent = copied ? "Copied ✓" : "Copy manually";
    clearTimeout(timeout);
    timeout = setTimeout(reset, 1800);
  });
  block.prepend(button);
  return reset;
}
