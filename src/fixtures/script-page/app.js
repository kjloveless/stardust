const button = document.getElementById("show-image");
const preview = document.getElementById("preview");
const status = document.getElementById("status");

button.addEventListener("click", () => {
    const image = document.createElement("img");
    image.src = "preview.png";
    image.alt = "Orange and blue sample image";
    preview.appendChild(image);
    status.textContent = "Image added.";
});

document.getElementById("load-json").addEventListener("click", async () => {
    status.textContent = "Loading…";
    try {
        const response = await fetch("preview.json");
        if (!response.ok) throw new Error("HTTP " + response.status);
        const data = await response.json();
        status.textContent = data.message;
    } catch (error) {
        status.textContent = "Could not load JSON. " + error.message;
    }
});
