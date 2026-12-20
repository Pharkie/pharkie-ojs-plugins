"""The single-article PDF replacement never patches metadata or other galleys."""

import json
import sys

import pytest

from backfill.html_pipeline import pipe13_patch_metadata as pipe13


@pytest.fixture
def article(tmp_path, monkeypatch):
    toc = tmp_path / 'toc.json'
    pdf = tmp_path / 'a.pdf'
    pdf.write_bytes(b'%PDF-1.7\n')
    toc.write_text(json.dumps({'articles': [
        {'title': 'Synthetic article', 'split_pdf': str(pdf)},
        {'title': 'Other article', 'split_pdf': str(tmp_path / 'b.pdf')},
    ]}))
    (tmp_path / 'a.jats.xml').write_text(
        '<article><front><article-meta>'
        '<article-id pub-id-type="publisher-id">42</article-id>'
        '<title-group><article-title>New title</article-title></title-group>'
        '</article-meta></front></article>')
    calls = []
    rows = [
        '42\tPDF\tarticle.pdf\tapplication/pdf',
        '42\tFull Text\tarticle.html\ttext/html',
        '42\tJATS\tarticle.xml\tapplication/xml',
    ]

    def sql(target, query):
        assert target == 'dev'
        assert query.strip().startswith('SELECT ')
        assert 'FROM publication_galleys' in query
        assert 'IN (42)' in query
        return '\n'.join(rows)

    def replace(target, copies):
        calls.append((target, copies))

    def reindex(*args):
        pytest.fail('PDF-only must not reindex')

    monkeypatch.setattr(pipe13, 'run_sql', sql)
    monkeypatch.setattr(pipe13, 'replace_galley_files', replace)
    monkeypatch.setattr(pipe13, 'reindex', reindex)
    return toc, pdf, rows, calls


def run(monkeypatch, toc, *args):
    monkeypatch.setattr(sys, 'argv', ['pipe13', str(toc), '--target', 'dev', *args])
    pipe13.main()


def test_confirmed_copy_is_one_pdf_only(article, monkeypatch):
    toc, pdf, _, calls = article
    run(monkeypatch, toc, '--article', '1', '--galleys', '--pdf-only', '--confirm')
    assert len(calls) == 1
    target, copies = calls[0]
    assert target == 'dev'
    assert len(copies) == 1
    assert copies[0][:2] == (str(pdf), '/var/www/files/article.pdf')


def test_dry_run_does_not_copy(article, monkeypatch, capsys):
    toc, _, _, calls = article
    run(monkeypatch, toc, '--article', '1', '--galleys', '--pdf-only')
    assert calls == []
    assert 'DRY RUN' in capsys.readouterr().out


@pytest.mark.parametrize('args', [
    ('--pdf-only', '--galleys'),
    ('--pdf-only', '--article', '1'),
    ('--pdf-only', '--galleys', '--article', '0'),
    ('--pdf-only', '--galleys', '--article', '3'),
])
def test_invalid_scope_refused(article, monkeypatch, args):
    toc, _, _, calls = article
    with pytest.raises(SystemExit) as exc:
        run(monkeypatch, toc, *args, '--confirm')
    assert exc.value.code != 0
    assert calls == []


@pytest.mark.parametrize('extra_pdf', [False, True])
def test_absent_or_ambiguous_pdf_destination(article, monkeypatch, extra_pdf):
    toc, _, rows, calls = article
    if extra_pdf:
        rows.append('42\tPDF\tother.pdf\tapplication/pdf')
    else:
        rows.pop(0)
    with pytest.raises(SystemExit) as exc:
        run(monkeypatch, toc, '--article', '1', '--galleys', '--pdf-only', '--confirm')
    assert exc.value.code != 0
    assert calls == []


def test_missing_pdf_source_refused(article, monkeypatch):
    toc, pdf, _, calls = article
    pdf.unlink()
    with pytest.raises(SystemExit) as exc:
        run(monkeypatch, toc, '--article', '1', '--galleys', '--pdf-only', '--confirm')
    assert exc.value.code != 0
    assert calls == []


def test_pdf_only_refuses_spec(monkeypatch):
    monkeypatch.setattr(sys, 'argv', ['pipe13', '--spec', 'unused.json', '--target', 'dev', '--pdf-only'])
    with pytest.raises(SystemExit) as exc:
        pipe13.main()
    assert exc.value.code != 0


@pytest.mark.parametrize('jats', [None, '<broken', '<article/>',
    '<article><article-id pub-id-type="publisher-id">42</article-id>'
    '<article-id pub-id-type="publisher-id">43</article-id></article>'])
def test_missing_or_ambiguous_article_identity(article, monkeypatch, jats):
    toc, pdf, _, calls = article
    path = pdf.with_suffix('.jats.xml')
    if jats is None:
        path.unlink()
    else:
        path.write_text(jats)
    with pytest.raises(SystemExit) as exc:
        run(monkeypatch, toc, '--article', '1', '--galleys', '--pdf-only', '--confirm')
    assert exc.value.code != 0
    assert calls == []


def test_pdf_from_content_addressed_store(article, monkeypatch, tmp_path):
    from hashlib import sha256

    toc, pdf, _, calls = article
    digest = sha256(pdf.read_bytes()).hexdigest()
    store = tmp_path / 'store'
    store.mkdir()
    stored_pdf = store / f'{digest}.pdf'
    pdf.rename(stored_pdf)
    (tmp_path / 'pdfs.sha256').write_text(f'{digest}  {pdf.name}\n')
    monkeypatch.setenv('SEA_JOURNAL_PDFS', str(tmp_path))
    run(monkeypatch, toc, '--article', '1', '--galleys', '--pdf-only', '--confirm')
    assert calls[0][1][0][:2] == (str(stored_pdf), '/var/www/files/article.pdf')


def test_missing_split_pdf_in_toc(article, monkeypatch):
    toc, _, _, calls = article
    content = json.loads(toc.read_text())
    content['articles'][0]['split_pdf'] = None
    toc.write_text(json.dumps(content))
    with pytest.raises(SystemExit) as exc:
        run(monkeypatch, toc, '--article', '1', '--galleys', '--pdf-only', '--confirm')
    assert exc.value.code != 0
    assert calls == []
