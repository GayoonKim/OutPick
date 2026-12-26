import UIKit

@MainActor
final class DeviceListViewController: UITableViewController {
    private let viewModel: DeviceListViewModel
    private let indicator = UIActivityIndicatorView(style: .medium)
    private let message = UILabel()

    init(viewModel: DeviceListViewModel) {
        self.viewModel = viewModel
        super.init(style: .insetGrouped)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "로그인한 기기"
        navigationItem.leftBarButtonItem = UIBarButtonItem(
            barButtonSystemItem: .done, target: self, action: #selector(close)
        )
        navigationItem.rightBarButtonItem = UIBarButtonItem(
            barButtonSystemItem: .refresh, target: self, action: #selector(load)
        )
        message.numberOfLines = 0
        message.textAlignment = .center
        message.textColor = .secondaryLabel
        viewModel.onChange = { [weak self] in self?.render() }
        load()
    }

    @objc private func close() { dismiss(animated: true) }

    @objc private func load() {
        Task { await viewModel.load() }
    }

    func refreshAfterLogin() {
        Task { await viewModel.load(afterLogin: true) }
    }

    private func render() {
        tableView.reloadData()
        tableView.isUserInteractionEnabled = !viewModel.isLoading
        if viewModel.isLoading {
            indicator.startAnimating()
            tableView.backgroundView = indicator
        } else {
            indicator.stopAnimating()
            message.text = viewModel.errorMessage ?? (viewModel.devices.isEmpty ? "로그인한 기기가 없어요." : nil)
            tableView.backgroundView = message.text == nil ? nil : message
            if let error = viewModel.errorMessage, !viewModel.devices.isEmpty {
                AlertManager.showAlertNoHandler(title: "기기 확인", message: error, viewController: self)
            }
        }
    }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        viewModel.devices.count
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let device = viewModel.devices[indexPath.row]
        let cell = UITableViewCell(style: .subtitle, reuseIdentifier: nil)
        cell.textLabel?.text = device.isCurrent ? "현재 기기" : "다른 기기"
        cell.detailTextLabel?.text = device.createdAt.formatted(date: .abbreviated, time: .standard)
        cell.accessoryType = device.isCurrent ? .checkmark : .disclosureIndicator
        cell.selectionStyle = device.isCurrent ? .none : .default
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        let device = viewModel.devices[indexPath.row]
        guard !device.isCurrent else { return }
        let time = device.createdAt.formatted(date: .abbreviated, time: .standard)
        let alert = UIAlertController(title: "이 기기를 로그아웃할까요?", message: time, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "취소", style: .cancel))
        alert.addAction(UIAlertAction(title: "로그아웃", style: .destructive) { [weak self] _ in
            Task { await self?.viewModel.end(device) }
        })
        present(alert, animated: true)
    }
}
