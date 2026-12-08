/** A rendered Markdown page. */
export type Rendered = { title: string; html: string };

/** A numbered section page, served at `slug`. */
export type Section = Rendered & { number: number; slug: string };

export type Pages = { intro: Rendered; sections: Section[] };
