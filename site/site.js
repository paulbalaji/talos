const jobs = document.querySelectorAll(".queue button");
function selectJob(selected) {
  for (const button of jobs) {
    button.setAttribute("aria-pressed", String(button === selected));
    document.getElementById(button.getAttribute("aria-controls")).hidden = button !== selected;
  }
}
for (const button of jobs) button.addEventListener("click", () => selectJob(button));
selectJob(jobs[0]);

const reviewer = document.querySelector("select");
function updateCommand() {
  document.getElementById("engine").textContent = reviewer.value;
}
reviewer.addEventListener("change", updateCommand);
updateCommand();

if (navigator.clipboard) {
  for (const block of document.querySelectorAll(".step pre")) {
    const button = document.createElement("button");
    button.textContent = "Copy";
    button.setAttribute("aria-live", "polite");
    button.addEventListener("click", async () => {
      try {
        await navigator.clipboard.writeText(block.querySelector("code").textContent);
        button.textContent = "Copied";
      } catch {
        button.textContent = "Select to copy";
      }
      setTimeout(() => { button.textContent = "Copy"; }, 1800);
    });
    block.prepend(button);
  }
}
