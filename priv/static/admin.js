(() => {
  const csvCell = (cell) => {
    let value = cell.dataset.csvValue ?? cell.textContent.trim();
    if (/^[\s\u0000-\u001f]*[=+\-@＝＋－＠]/u.test(value) || /^[\t\r\n]/.test(value)) value = "'" + value;
    return `"${value.replaceAll('"', '""')}"`;
  };

  document.addEventListener("click", (event) => {
    const button = event.target.closest("button[data-csv-table]");
    if (!button) return;

    const table = document.getElementById(button.dataset.csvTable);
    if (!table) return;

    const csv = Array.from(table.rows, (row) => Array.from(row.cells, csvCell).join(",")).join("\r\n");
    const url = URL.createObjectURL(new Blob([csv + "\r\n"], { type: "text/csv;charset=utf-8" }));
    const link = document.createElement("a");
    link.href = url;
    link.download = `${table.id}.csv`;
    document.body.append(link);
    link.click();
    link.remove();
    window.setTimeout(() => URL.revokeObjectURL(url), 1000);
  });

  const csrfToken = document.querySelector("meta[name='csrf-token']")?.getAttribute("content");
  if (window.Phoenix && window.LiveView) {
    const liveSocket = new window.LiveView.LiveSocket("/live", window.Phoenix.Socket, {
      params: { _csrf_token: csrfToken }
    });
    liveSocket.connect();
    window.liveSocket = liveSocket;
  }
})();
