import { mount } from "svelte";
import "./app.js";
import Dialogs from "./dialog/Dialogs.svelte";

mount(Dialogs, { target: document.getElementById("dialogs")! });
