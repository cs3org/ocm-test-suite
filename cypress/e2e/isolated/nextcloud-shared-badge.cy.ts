/// <reference types="cypress" />

import { fileRowShowsSharedBadge } from "../../support/adapters/nextcloud/shared/files";

const status = 'data-cy-files-list-row-action="sharing-status"';
const button = (label: string) => `<button ${status}>${label}</button>`;
const wrapped = (content: string) => `<li ${status}>${content}</li>`;
const row = (name: string, action: string) =>
  `<tr data-cy-files-list-row-name="${name}"><td>${name}</td><td>${action}</td></tr>`;

function check(title: string, action: string, expected: boolean, name = "report.txt", otherRow = "") {
  it(title, () => {
    cy.get("body").then(($body) => {
      const rows = otherRow + row(name, action);
      $body.html(
        `<table class="files-list__table"><tbody class="files-list__tbody">${rows}</tbody></table>`,
      );
      expect(fileRowShowsSharedBadge(name, $body)).to.equal(expected);
    });
  });
}

describe("fileRowShowsSharedBadge", () => {
  check(
    "accepts a label beside an icon and hidden text",
    button('<svg><title>Avatar</title></svg> Shared<span style="display:none">by Alice</span>'),
    true,
  );
  check("accepts a wrapped button", wrapped("<button><span> Shared </span></button>"), true);
  check("reads the label in order", button("<span>Sha</span>red"), true);
  check("ignores reversed text", button("<span>red</span>Sha"), false);
  check("ignores the file name", button("Share"), false, "Shared report.txt");
  check("ignores another row", button("Share"), false, "report.txt", row("other.txt", button("Shared")));
  check("ignores another action", '<button data-cy-files-list-row-action="other">Shared</button>', false);
  check("ignores text outside the button", wrapped("Shared<button><svg></svg></button>"), false);
  check("ignores a longer label", button("<span>Not</span> <span>Shared</span>"), false);
  check("ignores SVG text", button('<svg><title>Shared</title><text y="20">Shared</text></svg>'), false);
  check("ignores hidden text", button('<span style="display:none"><b>Shared</b></span>'), false);
  check("ignores transparent text", button('<span style="opacity:0">Shared</span>'), false);
  check("ignores visually hidden text", button('<span class="hidden-visually"><b>Shared</b></span>'), false);
});
