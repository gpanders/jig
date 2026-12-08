import { json } from "@sveltejs/kit";
import facts from "$facts";

export const prerender = true;

export const GET = () => json(facts);
