import { Routes, Route, NavLink, Navigate } from "react-router-dom";
import { isLoggedIn } from "./api";
import Login from "./pages/Login";
import Chat from "./pages/Chat";
import FilterAdmin from "./pages/FilterAdmin";
import AuditLog from "./pages/AuditLog";
import Dashboard from "./pages/Dashboard";
import Analytics from "./pages/Analytics";
import Config from "./pages/Config";

function Nav() {
  return (
    <nav className="bg-gray-900 border-b border-gray-700 px-6 py-3 flex items-center gap-6">
      <span className="font-bold text-indigo-400 text-lg mr-4">Guardian</span>
      {[
        { to: "/chat", label: "Chat" },
        { to: "/dashboard", label: "Dashboard" },
        { to: "/audit", label: "Audit Log" },
        { to: "/filters", label: "Filters" },
        { to: "/analytics", label: "Analytics" },
        { to: "/config", label: "Config" },
      ].map(({ to, label }) => (
        <NavLink
          key={to}
          to={to}
          className={({ isActive }) =>
            `text-sm px-3 py-1.5 rounded transition-colors ${
              isActive
                ? "bg-indigo-600 text-white"
                : "text-gray-400 hover:text-white hover:bg-gray-800"
            }`
          }
        >
          {label}
        </NavLink>
      ))}
      <div className="ml-auto">
        <button
          onClick={() => {
            localStorage.removeItem("guardian_api_key");
            window.location.href = "/login";
          }}
          className="text-xs text-gray-500 hover:text-gray-300 transition-colors"
        >
          Sign out
        </button>
      </div>
    </nav>
  );
}

function ProtectedLayout({ children }: { children: React.ReactNode }) {
  if (!isLoggedIn()) return <Navigate to="/login" replace />;
  return (
    <div className="min-h-screen bg-gray-950">
      <Nav />
      <main className="p-6">{children}</main>
    </div>
  );
}

export default function App() {
  return (
    <Routes>
      <Route path="/login" element={<Login />} />
      <Route
        path="/chat"
        element={
          <ProtectedLayout>
            <Chat />
          </ProtectedLayout>
        }
      />
      <Route
        path="/dashboard"
        element={
          <ProtectedLayout>
            <Dashboard />
          </ProtectedLayout>
        }
      />
      <Route
        path="/audit"
        element={
          <ProtectedLayout>
            <AuditLog />
          </ProtectedLayout>
        }
      />
      <Route
        path="/filters"
        element={
          <ProtectedLayout>
            <FilterAdmin />
          </ProtectedLayout>
        }
      />
      <Route
        path="/analytics"
        element={
          <ProtectedLayout>
            <Analytics />
          </ProtectedLayout>
        }
      />
      <Route
        path="/config"
        element={
          <ProtectedLayout>
            <Config />
          </ProtectedLayout>
        }
      />
      <Route path="*" element={<Navigate to={isLoggedIn() ? "/chat" : "/login"} replace />} />
    </Routes>
  );
}
