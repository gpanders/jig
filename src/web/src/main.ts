import { mount } from "svelte";
import "./app.js";
import Dialogs from "./dialog/Dialogs.svelte";
import Sidebar from "./sidebar/Sidebar.svelte";

mount(Dialogs, { target: document.getElementById("dialogs")! });
mount(Sidebar, { target: document.getElementById("sidebar")! });
