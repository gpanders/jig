import { json } from "@sveltejs/kit";
import commits from "$commits";

export const prerender = true;

export const GET = () => json(commits);
