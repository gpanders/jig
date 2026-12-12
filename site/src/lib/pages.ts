/** A second-level heading of a page. */
export type Heading = { id: string; text: string };

/** A rendered Markdown page: its title, HTML, second-level headings, and the ids of all its headings. */
export type Rendered = { title: string; html: string; headings: Heading[]; ids: string[] };

/** A numbered section page, served at `slug`. */
export type Section = Rendered & { number: number; slug: string };

export type Pages = { intro: Rendered; sections: Section[] };

/** A user docs page, served at `slug`. */
export type Doc = Rendered & { slug: string };

/** The user docs: the index page and the pages that it lists, in order. */
export type Docs = { intro: Doc; pages: Doc[] };
