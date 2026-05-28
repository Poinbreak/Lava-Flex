// app.js

// --- PRESET DATASETS FOR SIMULATION & FALLBACKS ---
const DATASETS = {
  success: {
    backup: {
      name: "eks-migration-backup-1",
      status: "Completed",
      startTimestamp: "2026-05-27T15:00:00Z",
      completionTimestamp: "2026-05-27T15:04:30Z",
      durationSeconds: 270,
      totalItems: 154,
      errors: 0,
      warnings: 0
    },
    restore: {
      name: "eks-migration-backup-1-restore",
      status: "Completed",
      startTimestamp: "2026-05-27T15:10:00Z",
      completionTimestamp: "2026-05-27T15:13:45Z",
      durationSeconds: 225,
      totalItems: 150,
      errors: 0,
      warnings: 2
    },
    overall: {
      status: "Success",
      totalDurationSeconds: 825,
      namespace: "my-app-namespace",
      sourceCluster: "eks-production-us-east-1",
      targetCluster: "local-bare-metal",
      timestamp: new Date().toISOString()
    },
    resources: {
      pods: { total: 6, running: 6, pending: 0, failed: 0 },
      deployments: { total: 3, ready: 3 },
      pvcs: { total: 2, bound: 2, totalStorageGi: 40 },
      services: { total: 3, loadBalancers: 1 },
      ingresses: { total: 1 }
    },
    logs: [
      { type: "success", text: "[OK] Preflight checks passed on source cluster eks-production-us-east-1." },
      { type: "info", text: "[INFO] S3 transit bucket created successfully: s3://velero-migration-transit-bucket" },
      { type: "info", text: "[INFO] Velero node-agents deployed on EKS. Triggering FSB backup..." },
      { type: "success", text: "[OK] Backup 'eks-migration-backup-1' completed. 154 resources snapshotted." },
      { type: "info", text: "[INFO] Configured StorageClass remapping on Local Cluster. Mapping: EKS classes -> standard." },
      { type: "info", text: "[INFO] Velero node-agents initialized on Local Cluster in ReadOnly sync mode." },
      { type: "info", text: "[INFO] Syncing restore operation: eks-migration-backup-1-restore..." },
      { type: "warning", text: "[WARN] PVC 'db-data-pvc' requested gp3. Remapped to standard successfully." },
      { type: "warning", text: "[WARN] Namespace RBAC warning: clusterrolebinding system:node-proxier ignored." },
      { type: "success", text: "[OK] Restore operation completed successfully on Local Cluster." },
      { type: "success", text: "[OK] All 6 Pods are running. Local storage volumes are bound." }
    ]
  },
  failure: {
    backup: {
      name: "eks-migration-backup-1",
      status: "Completed",
      startTimestamp: "2026-05-27T15:00:00Z",
      completionTimestamp: "2026-05-27T15:04:30Z",
      durationSeconds: 270,
      totalItems: 154,
      errors: 0,
      warnings: 0
    },
    restore: {
      name: "eks-migration-backup-1-restore",
      status: "Failed",
      startTimestamp: "2026-05-27T15:10:00Z",
      completionTimestamp: "2026-05-27T15:16:15Z",
      durationSeconds: 375,
      totalItems: 150,
      errors: 4,
      warnings: 8
    },
    overall: {
      status: "Failed",
      totalDurationSeconds: 975,
      namespace: "my-app-namespace",
      sourceCluster: "eks-production-us-east-1",
      targetCluster: "local-bare-metal",
      timestamp: new Date().toISOString()
    },
    resources: {
      pods: { total: 6, running: 2, pending: 3, failed: 1 },
      deployments: { total: 3, ready: 1 },
      pvcs: { total: 2, bound: 0, totalStorageGi: 40 },
      services: { total: 3, loadBalancers: 1 },
      ingresses: { total: 1 }
    },
    logs: [
      { type: "success", text: "[OK] Preflight checks passed on source cluster eks-production-us-east-1." },
      { type: "info", text: "[INFO] S3 transit bucket verified." },
      { type: "success", text: "[OK] Backup 'eks-migration-backup-1' completed. 154 resources snapshotted." },
      { type: "info", text: "[INFO] Velero node-agents initialized on Local Cluster in ReadOnly sync mode." },
      { type: "error", text: "[ERROR] Restore failed to bind PVC 'db-data-pvc'. StorageClass 'standard' provisioner failed." },
      { type: "error", text: "[ERROR] Storage Driver Error: Local hostpath provisioner standard failed to allocate disk space." },
      { type: "warning", text: "[WARN] Pod 'backend-deployment-55d8f6d6b-x92kl' stuck in Pending state due to missing volumes." },
      { type: "warning", text: "[WARN] Pod 'db-statefulset-0' is in CrashLoopBackOff. Error code: 137 (OOMKilled)." },
      { type: "error", text: "[ERROR] Pod crash detected in core database service." },
      { type: "error", text: "[FATAL] Velero restore completed with 4 fatal errors and 8 warnings." }
    ]
  }
};

// Global variables for tracking app state
let currentDatasetMode = 'success'; // toggled between 'success' and 'failure'
let chartResourcesInstance = null;
let chartDurationsInstance = null;
let fetchedData = null;

// --- INITIALIZATION ---
document.addEventListener("DOMContentLoaded", () => {
  // Initialize Lucide icons
  lucide.createIcons();
  
  // Set up event listeners
  document.getElementById("btn-refresh").addEventListener("click", loadDashboardData);
  document.getElementById("btn-toggle-mock").addEventListener("click", toggleSimulationMode);
  document.getElementById("search-resources").addEventListener("input", filterResourceTable);

  // Load initial data
  loadDashboardData();
});

// --- DATA FETCHING & STATE MANAGEMENT ---
async function loadDashboardData() {
  const refreshBtn = document.getElementById("btn-refresh");
  refreshBtn.classList.add("loading");
  refreshBtn.disabled = true;

  try {
    // Attempt to fetch stats.json
    const response = await fetch("stats.json");
    if (!response.ok) {
      throw new Error(`HTTP error! status: ${response.status}`);
    }
    
    const data = await response.json();
    fetchedData = data;
    
    // Supplement with static logs if not present in file
    if (!fetchedData.logs) {
      fetchedData.logs = currentDatasetMode === 'success' ? DATASETS.success.logs : DATASETS.failure.logs;
    }
    
    renderDashboard(fetchedData);
    console.log("Successfully loaded statistics from stats.json");
  } catch (error) {
    console.warn("Could not fetch stats.json (normal if loaded via file://). Falling back to mock dataset.", error);
    // Load local mock dataset based on current mode
    fetchedData = DATASETS[currentDatasetMode];
    renderDashboard(fetchedData);
  } finally {
    setTimeout(() => {
      refreshBtn.classList.remove("loading");
      refreshBtn.disabled = false;
    }, 500);
  }
}

function toggleSimulationMode() {
  const toggleBtn = document.getElementById("btn-toggle-mock");
  
  if (currentDatasetMode === 'success') {
    currentDatasetMode = 'failure';
    toggleBtn.innerHTML = `<i data-lucide="refresh-cw"></i><span>Simulate Success Case</span>`;
    toggleBtn.className = "btn btn-secondary alert-mode";
  } else {
    currentDatasetMode = 'success';
    toggleBtn.innerHTML = `<i data-lucide="refresh-cw"></i><span>Simulate Failure Case</span>`;
    toggleBtn.className = "btn btn-secondary";
  }
  
  lucide.createIcons();
  
  // Force reload with simulation data
  fetchedData = DATASETS[currentDatasetMode];
  renderDashboard(fetchedData);
}

// --- RENDERING PIPELINE ---
function renderDashboard(data) {
  updateStatusBadge(data.overall.status);
  updateMetadata(data.overall, data.backup, data.restore);
  updatePipelineJourney(data.overall.status);
  updateMetrics(data);
  renderCharts(data);
  populateResourceTable(data.resources);
  populateConsoleLogs(data.logs || []);
  
  document.getElementById("footer-gen-time").textContent = formatTimestamp(data.overall.timestamp);
}

// --- SUB-RENDERERS ---

// Status Badge Banner
function updateStatusBadge(status) {
  const badge = document.getElementById("status-badge");
  
  if (status === "Success") {
    badge.className = "badge-glow";
    badge.innerHTML = `<span class="pulse-dot"></span>MIGRATION COMPLETED`;
  } else if (status === "Partial Failure" || status === "Warning") {
    badge.className = "badge-glow partial";
    badge.innerHTML = `<span class="pulse-dot"></span>COMPLETED WITH WARNINGS`;
  } else {
    badge.className = "badge-glow failed";
    badge.innerHTML = `<span class="pulse-dot"></span>MIGRATION FAILED`;
  }
}

// Metadata Section
function updateMetadata(overall, backup, restore) {
  document.getElementById("val-source-cluster").textContent = overall.sourceCluster;
  document.getElementById("val-target-cluster").textContent = overall.targetCluster;
  document.getElementById("val-namespace").textContent = overall.namespace;
  document.getElementById("val-timestamp").textContent = formatTimestamp(overall.timestamp);

  // Update pipeline names
  document.getElementById("pipe-eks-name").textContent = overall.sourceCluster;
  document.getElementById("pipe-s3-name").textContent = backup.name ? `s3://${backup.name}-transit` : "Transit Bucket";
  document.getElementById("pipe-local-name").textContent = overall.targetCluster;
}

// Visual Pipeline Progress Tracker
function updatePipelineJourney(status) {
  const nodeLocal = document.getElementById("node-local");
  const connectorRestore = document.getElementById("connector-restore");
  
  if (status === "Success") {
    nodeLocal.className = "pipeline-node active";
    connectorRestore.className = "pipeline-connector active";
  } else if (status === "Partial Failure") {
    nodeLocal.className = "pipeline-node active";
    connectorRestore.className = "pipeline-connector active";
  } else {
    nodeLocal.className = "pipeline-node failed";
    connectorRestore.className = "pipeline-connector failed";
  }
}

// Counter and Metrics updates
function updateMetrics(data) {
  const { backup, restore, overall, resources } = data;
  
  // Calculate total resources count
  const totalCount = (resources.pods.total || 0) + 
                     (resources.deployments.total || 0) + 
                     (resources.pvcs.total || 0) + 
                     (resources.services.total || 0) + 
                     (resources.ingresses.total || 0);

  // Animate counter values
  animateCounter("stat-total-duration", overall.totalDurationSeconds, 1000);
  animateCounter("stat-total-resources", totalCount, 1000);
  animateCounter("stat-total-storage", resources.pvcs.totalStorageGi, 1000);
  
  // Success Rate calculation
  let successRate = 100;
  let totalErrors = (backup.errors || 0) + (restore.errors || 0);
  let totalWarnings = (backup.warnings || 0) + (restore.warnings || 0);
  
  // Custom formula for success rate representation
  if (overall.status === "Failed") {
    successRate = Math.max(30, 100 - (totalErrors * 15 + totalWarnings * 5));
  } else if (overall.status === "Partial Failure" || totalWarnings > 0) {
    successRate = Math.max(80, 100 - (totalWarnings * 4));
  }
  
  animateCounter("stat-success-rate", Math.min(100, Math.round(successRate)), 1000);

  // Subtitles / Descriptions
  document.getElementById("stat-duration-desc").textContent = `Backup: ${backup.durationSeconds}s | Restore: ${restore.durationSeconds}s`;
  document.getElementById("stat-resources-desc").textContent = `Backup items: ${backup.totalItems} | Restored: ${restore.totalItems}`;
  document.getElementById("stat-storage-desc").textContent = `Capacity: ${resources.pvcs.totalStorageGi} GiB remapped to standard`;
  document.getElementById("stat-errors-warnings").textContent = `${totalErrors} errors | ${totalWarnings} warnings`;

  // Animate progress bars
  document.getElementById("progress-duration").style.width = "100%";
  
  const resourcePercent = (restore.totalItems / Math.max(1, backup.totalItems)) * 100;
  document.getElementById("progress-resources").style.width = `${Math.min(100, resourcePercent)}%`;
  
  const storagePercent = resources.pvcs.total > 0 ? (resources.pvcs.bound / resources.pvcs.total) * 100 : 100;
  document.getElementById("progress-storage").style.width = `${storagePercent}%`;
  
  const successProgressBar = document.getElementById("progress-success");
  successProgressBar.style.width = `${successRate}%`;
  
  // Adjust success colors
  const successIcon = document.getElementById("success-rate-icon");
  if (overall.status === "Success") {
    successProgressBar.className = "progress-bar bg-emerald";
    successIcon.className = "metric-icon text-emerald";
    successIcon.setAttribute("data-lucide", "shield-check");
  } else if (overall.status === "Partial Failure") {
    successProgressBar.className = "progress-bar bg-amber";
    successIcon.className = "metric-icon text-amber";
    successIcon.setAttribute("data-lucide", "alert-triangle");
  } else {
    successProgressBar.className = "progress-bar bg-rose";
    successIcon.className = "metric-icon text-rose";
    successIcon.setAttribute("data-lucide", "shield-alert");
  }
  lucide.createIcons();
}

// Chart.js Visualizations
function renderCharts(data) {
  const { resources, backup, restore } = data;
  
  // Destructure for readability
  const resData = [
    resources.pods.total,
    resources.deployments.total,
    resources.pvcs.total,
    resources.services.total,
    resources.ingresses.total
  ];

  // 1. Doughnut Chart: Resources Distribution
  if (chartResourcesInstance) {
    chartResourcesInstance.destroy();
  }
  
  const ctxResources = document.getElementById("chart-resources").getContext("2d");
  chartResourcesInstance = new Chart(ctxResources, {
    type: 'doughnut',
    data: {
      labels: ['Pods', 'Deployments', 'PVCs', 'Services', 'Ingresses'],
      datasets: [{
        data: resData,
        backgroundColor: [
          '#a855f7', // Purple (Pods)
          '#3b82f6', // Blue (Deployments)
          '#10b981', // Emerald (PVCs)
          '#06b6d4', // Cyan (Services)
          '#f59e0b'  // Amber (Ingresses)
        ],
        borderWidth: 2,
        borderColor: '#110e20',
        hoverOffset: 8
      }]
    },
    options: {
      responsive: true,
      maintainAspectRatio: false,
      plugins: {
        legend: {
          position: 'right',
          labels: {
            color: '#c9c6de',
            font: { family: 'Inter', size: 12 }
          }
        }
      },
      cutout: '65%'
    }
  });

  // 2. Bar Chart: Durations Comparison
  if (chartDurationsInstance) {
    chartDurationsInstance.destroy();
  }

  const ctxDurations = document.getElementById("chart-durations").getContext("2d");
  chartDurationsInstance = new Chart(ctxDurations, {
    type: 'bar',
    data: {
      labels: ['Backup Phase', 'Restore Phase'],
      datasets: [{
        label: 'Duration (Seconds)',
        data: [backup.durationSeconds, restore.durationSeconds],
        backgroundColor: [
          'rgba(6, 182, 212, 0.7)', // Cyan transparent
          'rgba(168, 85, 247, 0.7)'  // Purple transparent
        ],
        borderColor: [
          '#06b6d4',
          '#a855f7'
        ],
        borderWidth: 1.5,
        borderRadius: 6
      }]
    },
    options: {
      responsive: true,
      maintainAspectRatio: false,
      plugins: {
        legend: {
          display: false
        }
      },
      scales: {
        x: {
          grid: { color: 'rgba(255, 255, 255, 0.05)' },
          ticks: { color: '#8e8aa0', font: { family: 'Inter' } }
        },
        y: {
          grid: { color: 'rgba(255, 255, 255, 0.05)' },
          ticks: { color: '#8e8aa0', font: { family: 'Inter' } },
          beginAtZero: true
        }
      }
    }
  });
}

// Table generation for resource health list
function populateResourceTable(resources) {
  const tbody = document.getElementById("resources-table-body");
  tbody.innerHTML = "";
  
  const resourceList = [
    {
      type: "Pods",
      icon: "server",
      total: resources.pods.total,
      healthy: resources.pods.running,
      statusRatio: `${resources.pods.running}/${resources.pods.total}`,
      percent: resources.pods.total > 0 ? (resources.pods.running / resources.pods.total) * 100 : 100,
      statusText: resources.pods.failed > 0 ? "CrashLoopBackOff" : (resources.pods.pending > 0 ? "Pending" : "Healthy"),
      statusClass: resources.pods.failed > 0 ? "danger" : (resources.pods.pending > 0 ? "warning" : "healthy")
    },
    {
      type: "Deployments",
      icon: "layers",
      total: resources.deployments.total,
      healthy: resources.deployments.ready,
      statusRatio: `${resources.deployments.ready}/${resources.deployments.total}`,
      percent: resources.deployments.total > 0 ? (resources.deployments.ready / resources.deployments.total) * 100 : 100,
      statusText: resources.deployments.ready === resources.deployments.total ? "Ready" : "Degraded",
      statusClass: resources.deployments.ready === resources.deployments.total ? "healthy" : "warning"
    },
    {
      type: "Persistent Volume Claims",
      icon: "database",
      total: resources.pvcs.total,
      healthy: resources.pvcs.bound,
      statusRatio: `${resources.pvcs.bound}/${resources.pvcs.total}`,
      percent: resources.pvcs.total > 0 ? (resources.pvcs.bound / resources.pvcs.total) * 100 : 100,
      statusText: resources.pvcs.bound === resources.pvcs.total ? "Bound" : "Unbound",
      statusClass: resources.pvcs.bound === resources.pvcs.total ? "healthy" : "danger"
    },
    {
      type: "Services",
      icon: "network",
      total: resources.services.total,
      healthy: resources.services.total, // Simple assumption
      statusRatio: `${resources.services.total}/${resources.services.total}`,
      percent: 100,
      statusText: "Active",
      statusClass: "healthy"
    },
    {
      type: "Ingresses",
      icon: "globe",
      total: resources.ingresses.total,
      healthy: resources.ingresses.total,
      statusRatio: `${resources.ingresses.total}/${resources.ingresses.total}`,
      percent: 100,
      statusText: "Routed",
      statusClass: "healthy"
    }
  ];

  resourceList.forEach(item => {
    const tr = document.createElement("tr");
    
    tr.innerHTML = `
      <td>
        <div class="resource-type-cell">
          <div class="resource-icon-box">
            <i data-lucide="${item.icon}"></i>
          </div>
          <span>${item.type}</span>
        </div>
      </td>
      <td>${item.total}</td>
      <td>${item.healthy}</td>
      <td>
        <div style="display: flex; align-items: center; gap: 0.5rem;">
          <span style="font-size: 0.8rem; min-width: 30px;">${item.statusRatio}</span>
          <div class="ratio-bar-bg">
            <div class="ratio-bar-fill" style="width: ${item.percent}%; background: ${item.statusClass === 'healthy' ? 'var(--accent-emerald)' : (item.statusClass === 'warning' ? 'var(--accent-amber)' : 'var(--accent-rose)')};"></div>
          </div>
        </div>
      </td>
      <td>
        <span class="tag-status ${item.statusClass}">${item.statusText}</span>
      </td>
    `;
    
    tbody.appendChild(tr);
  });
  
  lucide.createIcons();
}

// Console Logs
function populateConsoleLogs(logs) {
  const consoleContainer = document.getElementById("console-logs");
  const badge = document.getElementById("console-badge-count");
  
  consoleContainer.innerHTML = "";
  let warningCount = 0;
  let errorCount = 0;

  logs.forEach(log => {
    const line = document.createElement("div");
    line.className = `log-line log-${log.type}`;
    line.textContent = log.text;
    consoleContainer.appendChild(line);
    
    if (log.type === "warning") warningCount++;
    if (log.type === "error") errorCount++;
  });

  // Scroll logs container to bottom
  consoleContainer.scrollTop = consoleContainer.scrollHeight;

  // Set console badge count
  if (errorCount > 0) {
    badge.className = "console-badge danger";
    badge.textContent = `${errorCount} Errors | ${warningCount} Warnings`;
  } else if (warningCount > 0) {
    badge.className = "console-badge warning";
    badge.textContent = `${warningCount} Warnings`;
  } else {
    badge.className = "console-badge success";
    badge.textContent = "System Healthy";
  }
}

// --- UTILITIES ---

// Smooth counter animation
function animateCounter(elementId, targetValue, durationMs) {
  const element = document.getElementById(elementId);
  if (!element) return;
  
  let startTimestamp = null;
  const startValue = 0;
  
  const step = (timestamp) => {
    if (!startTimestamp) startTimestamp = timestamp;
    const progress = Math.min((timestamp - startTimestamp) / durationMs, 1);
    const currentValue = Math.floor(progress * (targetValue - startValue) + startValue);
    
    element.textContent = currentValue;
    
    if (progress < 1) {
      window.requestAnimationFrame(step);
    } else {
      element.textContent = targetValue;
    }
  };
  
  window.requestAnimationFrame(step);
}

// Search Filter
function filterResourceTable() {
  const query = document.getElementById("search-resources").value.toLowerCase();
  const rows = document.querySelectorAll("#resources-table-body tr");
  
  rows.forEach(row => {
    const resourceName = row.querySelector(".resource-type-cell span").textContent.toLowerCase();
    if (resourceName.includes(query)) {
      row.style.display = "";
    } else {
      row.style.display = "none";
    }
  });
}

// ISO Date parser / formatter
function formatTimestamp(isoString) {
  if (!isoString) return "-";
  try {
    const date = new Date(isoString);
    return date.toISOString().replace(/T/, ' ').replace(/\..+/, '') + ' UTC';
  } catch (e) {
    return isoString;
  }
}
