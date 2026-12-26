import SwiftUI

struct JobTypesManagementView: View {
    @EnvironmentObject var projectStore: ProjectStore
    @EnvironmentObject private var smartCache: SmartCacheService
    @Environment(\.dismiss) private var dismiss
    @State private var showingAddJobType = false
    /// The job type "Delete" was tapped on, until the question is answered.
    @State private var jobTypeToDelete: String?
    /// The job type that was not deleted, and why.
    @State private var notDeleted: (name: String, reason: JobTypeStays)?
    
    var body: some View {
        NavigationView {
            VStack(spacing: 0) {
                jobTypesNavyHeader

                VStack(spacing: 0) {
                    if projectStore.jobTypes.isEmpty {
                        VStack(spacing: 16) {
                            PPIconTile(symbol: "folder.fill", family: .people, size: PPMetrics.quickActionIcon, lifted: true)

                            Text("No Job Types Added Yet")
                                .font(.system(.title2, design: .rounded))
                                .fontWeight(.bold)
                                .multilineTextAlignment(.center)

                            Text("Add job types that you can assign to your projects. These will appear as options when creating or editing projects.")
                                .font(.body)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)

                            Text("Recommended: Create job types like 'CAT A', 'CAT B', 'Small Works', 'Maintenance', or any custom types you use.")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)

                            Button("Add Your First Job Type") {
                                showingAddJobType = true
                            }
                            .accessibilityIdentifier("jobTypesManagement.addYourFirstJobType")
                            .ppProminentCapsule()
                            .onlineOnly(isOnline: smartCache.isOnline)
                            .padding(.top, 4)
                        }
                        .padding(20)
                        .frame(maxWidth: .infinity)
                        .background(PPColor.card, in: RoundedRectangle(cornerRadius: PPMetrics.cardRadius, style: .continuous))
                        .padding(.top, 20)

                        Spacer(minLength: 0)
                    } else {
                        if !smartCache.isOnline {
                            Label(OfflinePolicy.onlineOnlyMessage, systemImage: "wifi.slash")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.top, 12)
                                .accessibilityIdentifier("offlinePolicy.onlineOnlyMessage")
                        }
                        PPGroupLabel(text: "Job types")
                        List {
                            ForEach(projectStore.jobTypes.sorted(), id: \.self) { jobType in
                                HStack(spacing: 13) {
                                    PPIconTile(symbol: "folder.fill", family: .people, size: PPMetrics.menuIcon)
                                    Text(jobType)
                                        .font(.body)
                                        .foregroundStyle(.primary)
                                    Spacer()
                                }
                                .padding(.vertical, 6)
                                .listRowBackground(PPColor.card)
                                .swipeActions(edge: .trailing) {
                                    // RULEBOOK §2: job types are organisation settings, online only.
                                    if smartCache.isOnline {
                                        Button("Delete") { askToDelete(jobType) }
                                            .tint(.red)
                                            .accessibilityIdentifier("jobTypesManagement.delete.\(AccessibilityID.token(jobType))")
                                    }
                                }
                            }
                        }
                        .listStyle(PlainListStyle())
                        .scrollContentBackground(.hidden)
                        .background(PPColor.card)
                        .clipShape(RoundedRectangle(cornerRadius: PPMetrics.cardRadius, style: .continuous))
                        .padding(.bottom, 16)
                    }
                }
                .frame(maxHeight: .infinity, alignment: .top)
                .ppContentSheet()
            }
            .background(PPColor.page.ignoresSafeArea())
            .navigationTitle("Job Types Management")
            .navigationBarTitleDisplayMode(.inline)
            .ppNavyNavigationBar()
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button(action: { dismiss() }) {
                        Image(systemName: "xmark")
                    }
                    .buttonStyle(PPOnNavyCircleButtonStyle(size: 36))
                    .accessibilityIdentifier("jobTypesManagement.close")
                }

                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Add Job Type") {
                        showingAddJobType = true
                    }
                    .fontWeight(.semibold)
                    .foregroundStyle(.white)
                    .accessibilityIdentifier("jobTypesManagement.addJobType")
                    .disabled(!smartCache.isOnline)
                }
            }
            .sheet(isPresented: $showingAddJobType) {
                AddJobTypeView()
                    .environmentObject(projectStore)
            }
            .alert(
                "Delete \"\(jobTypeToDelete ?? "")\"?",
                isPresented: Binding(get: { jobTypeToDelete != nil }, set: { if !$0 { jobTypeToDelete = nil } }),
                presenting: jobTypeToDelete
            ) { jobType in
                Button("Cancel", role: .cancel) {}
                    .accessibilityIdentifier("jobTypesManagement.cancelDelete")
                Button("Delete", role: .destructive) { deleteJobType(jobType) }
                    .accessibilityIdentifier("jobTypesManagement.confirmDelete")
            }
            .alert(
                "\"\(notDeleted?.name ?? "")\" was not deleted",
                isPresented: Binding(get: { notDeleted != nil }, set: { if !$0 { notDeleted = nil } })
            ) {
                Button("OK", role: .cancel) {}
                    .accessibilityIdentifier("jobTypesManagement.notDeletedOk")
            } message: {
                Text(notDeleted?.reason.message ?? "")
            }
        }
    }

    /// Home-style navy header with the number of job types already loaded.
    private var jobTypesNavyHeader: some View {
        let count = projectStore.jobTypes.count
        return VStack(alignment: .leading, spacing: 8) {
            PPOverviewTitle(
                eyebrow: "Your job types",
                count: "\(count)",
                countLabel: count == 1 ? "job type" : "job types"
            )
            Text("Options shown when you create or edit a project.")
                .font(.footnote)
                .foregroundStyle(PPColor.onNavySecondary)
        }
        .padding(.horizontal, PPMetrics.screenGutter)
        .padding(.top, 12)
        .padding(.bottom, PPMetrics.headerBottomPadding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .ppNavyHeader()
    }

    /// Point 132: one that would be back the next time the list loads is not deleted, and the page says why; any other is
    /// asked first, as on the website.
    private func askToDelete(_ jobType: String) {
        if let reason = projectStore.jobTypeStays(jobType) {
            notDeleted = (jobType, reason)
        } else {
            jobTypeToDelete = jobType
        }
    }

    private func deleteJobType(_ jobType: String) {
        projectStore.removeJobType(jobType)
        // Local result: removeJobType writes in the background and reports no result here.
        Feedback.saved(true)
    }
}

struct AddJobTypeView: View {
    @EnvironmentObject var projectStore: ProjectStore
    @EnvironmentObject private var smartCache: SmartCacheService
    @Environment(\.dismiss) private var dismiss
    @State private var jobTypeName = ""
    @State private var errorMessage: String?
    
    var body: some View {
        NavigationView {
            VStack(spacing: 20) {
                Text("Add New Job Type")
                    .font(.title2)
                    .fontWeight(.bold)
                
                Text("Enter the name of the job type you want to add for your projects.")
                    .font(.body)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal)
                
                VStack(alignment: .leading, spacing: 8) {
                    Text("Job Type Name")
                        .font(.headline)
                    
                    TextField("e.g., Renovation, New Build, Repair", text: $jobTypeName)
                        .accessibilityIdentifier("addJobType.eGRenovationNewBuildRepair")
                        .textFieldStyle(.roundedBorder)
                }
                .padding(.horizontal)
                
                if let errorMessage = errorMessage {
                    Text(errorMessage)
                        .foregroundColor(.red)
                        .font(.caption)
                        .padding(.horizontal)
                }
                
                Spacer()
                
                Button("Create New Job Type") {
                    addJobType()
                }
                .accessibilityIdentifier("addJobType.createNewJobType")
                .buttonStyle(.borderedProminent)
                .disabled(jobTypeName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .onlineOnly(isOnline: smartCache.isOnline)
                .padding()
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Done") {
                        dismiss()
                    }
                        .accessibilityIdentifier("addJobType.done")
                }
            }
        }
    }
    
    private func addJobType() {
        let trimmedJobType = jobTypeName.trimmingCharacters(in: .whitespacesAndNewlines)
        
        // RULEBOOK 1.175.0 `jobTypeNameRefusal`: an empty name, or one already listed.
        if let refusal = CanonicalBusinessEngine.jobTypeNameRefusal(jobTypeName, shown: Array(projectStore.jobTypes)) {
            errorMessage = refusal
            return
        }
        
        projectStore.addJobType(trimmedJobType)
        dismiss()
        // Local result: addJobType writes in the background and reports no result here.
        Feedback.saved(true)
    }
}

#Preview {
    JobTypesManagementView()
        .environmentObject(ProjectStore())
        .environmentObject(SmartCacheService())
}

